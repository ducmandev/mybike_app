// Lớp session crypto — đã xác minh trực tiếp trên stock firmware
// `vcu-1.14.0`, `mainPcb-1.14.0`, `beta-1.14.1`, `vcu-1.15.0`, `mainPcb-1.15.0`
// (`BLEAuth.cpp` + `BLEProtectedChar`) và HCI btsnoop capture.
//
// Công thức đã xác minh 100%:
//   sessionKey = HKDF-SHA256(
//       ikm  = utf8(versionUUID) || utf8(password),
//       salt = preWriteNonce15 (15 bytes đọc TRƯỚC khi ghi 5e9a2c71),
//       info = 'DBsess1', L = 32)
//   protected write frame = u32le(counter) || data || HMAC-SHA256(
//       sessionKey, 0x57('W') || u32le(counter) || uuid16_BE || data)[0:4]
//   protected read = [u32le(readCounter)][ciphertext]
//       keystream block i = HMAC-SHA256(
//           sessionKey, 0x52('R') || u32le(readCounter) || uuid16_BE || u32le(i))

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class BikeSessionCrypto {
  BikeSessionCrypto(this.sessionKey);

  final Uint8List sessionKey;

  static const infoSalt = 'DBsess1';
  static const writePrefix = 0x57; // 'W'
  static const readPrefix = 0x52; // 'R'
  static const hmacTagLen = 4;
  static const keystreamBlock = 32;

  // ------------------------------------------------------------------
  // Derive
  // ------------------------------------------------------------------

  /// HKDF-Extract + Expand 1 block:
  /// - [pairingToken]: `versionUUID` ứng với phiên bản firmware đọc từ `d1da175e`
  /// - [password]: mật khẩu BLE đã đăng ký trong NVS `ble-auth/password` (≤ 20 ASCII)
  /// - [challenge]: 15 byte `nonce15` đọc từ `5e9a2c71` TRƯỚC khi ghi response
  static Uint8List deriveSessionKey({
    required String pairingToken,
    required String password,
    required Uint8List challenge,
  }) {
    final ikm = [...utf8.encode(pairingToken), ...utf8.encode(password)];
    final prk = _hmac(challenge, ikm);
    final info = [...utf8.encode(infoSalt), 0x01];
    return _hmac(prk, info);
  }

  // ------------------------------------------------------------------
  // Protected write
  // ------------------------------------------------------------------

  /// Frame ghi: [u32le(counter)][data][hmac-tag 4B].
  /// HMAC tính trên ['W'][u32le(counter)][uuid16_BE][data].
  static Uint8List buildProtectedWrite({
    required Uint8List sessionKey,
    required int counter,
    required String characteristicUuid,
    required List<int> data,
  }) {
    final counterLe = u32le(counter);
    final uuidBytes = uuidToBytes(characteristicUuid);
    final body = [writePrefix, ...counterLe, ...uuidBytes, ...data];
    final tag = _hmac(sessionKey, body).sublist(0, hmacTagLen);
    return Uint8List.fromList([...counterLe, ...data, ...tag]);
  }

  // ------------------------------------------------------------------
  // Protected read
  // ------------------------------------------------------------------

  /// Đọc 4-byte `u32le` readCounter từ đầu gói Protected Read. Trả về -1 nếu < 4 byte.
  static int extractReadCounter(List<int> response) {
    if (response.length < 4) return -1;
    return response[0] |
        (response[1] << 8) |
        (response[2] << 16) |
        (response[3] << 24);
  }

  /// Giải mã Protected Read: [header 4B = u32le readCounter][ciphertext].
  /// Khi truyền [expectedLength], tự động cắt bỏ stale-tail byte thừa của NimBLE `AttValue`.
  static Uint8List decryptProtectedRead({
    required Uint8List sessionKey,
    required String characteristicUuid,
    required List<int> response,
    int? expectedLength,
  }) {
    if (response.length < 4) return Uint8List(0);
    final header = response.sublist(0, 4);
    final cipher = response.sublist(4);
    final uuidBytes = uuidToBytes(characteristicUuid);
    final out = Uint8List(cipher.length);
    var block = 0;
    for (var off = 0; off < cipher.length; off += keystreamBlock, block++) {
      final ks = _hmac(
        sessionKey,
        [readPrefix, ...header, ...uuidBytes, ...u32le(block)],
      );
      final chunk = (cipher.length - off).clamp(0, keystreamBlock);
      for (var t = 0; t < chunk; t++) {
        out[off + t] = cipher[off + t] ^ ks[t];
      }
    }
    if (expectedLength != null && out.length > expectedLength) {
      return Uint8List.sublistView(out, 0, expectedLength);
    }
    return out;
  }

  // ------------------------------------------------------------------
  // Auth responses (`5e9a2c71` & `c8eaf27b` & legacy `4cb05df8`)
  // ------------------------------------------------------------------

  /// Response 16B ghi lên `5e9a2c71` (`APP_AUTH`):
  /// `HMAC-SHA256(key = utf8(pairingToken), msg = 'DBauth' || nonce15)[0:16]`.
  static Uint8List computeAuthResponse({
    required String pairingToken,
    required Uint8List nonce15,
  }) {
    final msg = Uint8List.fromList([...utf8.encode('DBauth'), ...nonce15]);
    return Uint8List.fromList(
      _hmac(utf8.encode(pairingToken), msg).sublist(0, 16),
    );
  }

  /// Response 16B cho firmware đời cũ trên `LEGACY_APP_AUTH` (`4cb05df8`).
  static Uint8List computeLegacyAuthResponse({
    required String password,
    required Uint8List challenge16,
  }) {
    if (challenge16.length < 15) {
      throw ArgumentError('challenge16 phải có ít nhất 15 bytes');
    }
    final nonce15 = challenge16.sublist(0, 15);
    final msg = Uint8List.fromList([...utf8.encode('DBauth'), ...nonce15]);
    return Uint8List.fromList(
      _hmac(utf8.encode(password), msg).sublist(0, 16),
    );
  }

  /// Giải challenge 4B từ `c8eaf27b` (`AUTHENTICATION`) cho luồng Auto-Reconnect (Flow A):
  /// `challenge = u32le(challengeRaw) >>> 1`
  /// `response = lowercase_hex(SHA256(decimal(challenge) + password))` (64 ASCII).
  static String computeAppAuthChallengeResponse({
    required List<int> challengeRaw,
    required String password,
  }) {
    if (challengeRaw.length < 4) {
      throw ArgumentError('challengeRaw phải có ít nhất 4 bytes');
    }
    final u32 = ByteData.sublistView(Uint8List.fromList(challengeRaw))
        .getUint32(0, Endian.little);
    final challenge = u32 >>> 1;
    final hashInput = '$challenge$password';
    return sha256.convert(utf8.encode(hashInput)).toString().toLowerCase();
  }

  // ------------------------------------------------------------------
  // Helpers
  // ------------------------------------------------------------------

  static Uint8List u32le(int v) => Uint8List.fromList([
        v & 0xff,
        (v >> 8) & 0xff,
        (v >> 16) & 0xff,
        (v >> 24) & 0xff,
      ]);

  /// UUID 128-bit string → 16 byte big-endian (theo đúng thứ tự chuỗi RFC 4122).
  static Uint8List uuidToBytes(String uuid) {
    final hex = uuid.replaceAll('-', '').replaceAll(' ', '');
    if (hex.length != 32) {
      throw FormatException('UUID không hợp lệ: $uuid');
    }
    return Uint8List.fromList([
      for (var i = 0; i < 32; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);
  }

  static Uint8List _hmac(List<int> key, List<int> msg) =>
      Uint8List.fromList(Hmac(sha256, key).convert(msg).bytes);

  /// Public HMAC-SHA256 — dùng cho auth handshake 'DBauth'.
  static Uint8List hmacPublic(List<int> key, List<int> msg) => _hmac(key, msg);
}
