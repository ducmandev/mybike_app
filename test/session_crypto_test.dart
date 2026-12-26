// Test session crypto, firmware version token resolution, Flow A/B pre-write nonce,
// strict telemetry physics oracle, stale-tail slicing, log redaction, secure storage
// migration, and Android < 12 BLE permissions.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/ble/ble_logger.dart';
import 'package:mybike_app/core/ble/ble_permissions.dart';
import 'package:mybike_app/core/ble/gatt.dart';
import 'package:mybike_app/core/proto/bike_log.dart';
import 'package:mybike_app/core/session/bike_session_crypto.dart';

const sessionKeyHex =
    '1a405dead15ec46d76f6eead2c105cb986a96c63dd59e63d58e14cbcb906ab22';
const testUuid = '84c7be0b-7619-45c1-a503-95f4ff8736ed';

Uint8List _hex(String s) => Uint8List.fromList([
      for (var i = 0; i < s.length; i += 2)
        int.parse(s.substring(i, i + 2), radix: 16),
    ]);

String _hexTo(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// Helper mô phỏng firmware mã hóa Protected Read (`[u32le(counter)][cipher XOR ks]`).
Uint8List _encryptProtectedRead({
  required Uint8List sessionKey,
  required int counter,
  required String characteristicUuid,
  required List<int> plaintext,
  List<int> staleTail = const [],
}) {
  final header = BikeSessionCrypto.u32le(counter);
  final uuidBytes = BikeSessionCrypto.uuidToBytes(characteristicUuid);
  final fullPlain = [...plaintext, ...staleTail];
  final cipher = Uint8List(fullPlain.length);
  var block = 0;
  for (var off = 0; off < fullPlain.length; off += 32, block++) {
    final ks = Hmac(sha256, sessionKey).convert([
      BikeSessionCrypto.readPrefix,
      ...header,
      ...uuidBytes,
      ...BikeSessionCrypto.u32le(block),
    ]).bytes;
    final chunk = (fullPlain.length - off).clamp(0, 32);
    for (var t = 0; t < chunk; t++) {
      cipher[off + t] = fullPlain[off + t] ^ ks[t];
    }
  }
  return Uint8List.fromList([...header, ...cipher]);
}

/// Tạo gói 41B Dashboard hợp lệ về mặt vật lý.
Uint8List _buildValidDashboard41B({
  double odo = 1234.5,
  double speed = 35.0,
  double current = -15.5,
  double voltage = 75.8,
  int soc = 63,
  double bmsTemp = 29.0,
  double motorTemp = 34.0,
  double ecuTemp = 32.0,
  int state = 3, // DRIVE
  int errorMask = 0,
  double kmLeft = 171.4,
}) {
  final buf = Uint8List(41);
  final bd = ByteData.sublistView(buf);
  bd.setFloat32(0, odo, Endian.little);
  bd.setFloat32(4, speed, Endian.little);
  bd.setFloat32(8, current, Endian.little);
  buf[12] = 0;
  buf[13] = 0;
  buf[14] = 0;
  bd.setFloat32(15, voltage, Endian.little);
  buf[19] = soc;
  bd.setFloat32(20, bmsTemp, Endian.little);
  bd.setFloat32(24, motorTemp, Endian.little);
  bd.setFloat32(28, ecuTemp, Endian.little);
  buf[32] = state;
  bd.setUint32(33, errorMask, Endian.little);
  bd.setFloat32(37, kmLeft, Endian.little);
  return buf;
}

void main() {
  group('Core Session Crypto Vectors', () {
    test('deriveSessionKey khớp HKDF vector Python', () {
      final sk = BikeSessionCrypto.deriveSessionKey(
        pairingToken: '123456',
        password: 'abc123def',
        challenge: Uint8List.fromList([1, 2, 3, 4, 5]),
      );
      expect(_hexTo(sk), sessionKeyHex);
    });

    test('u32le little-endian', () {
      expect(_hexTo(BikeSessionCrypto.u32le(7)), '07000000');
      expect(_hexTo(BikeSessionCrypto.u32le(0x12345678)), '78563412');
    });

    test('uuidToBytes bỏ dash theo thứ tự big-endian RFC 4122', () {
      final b = BikeSessionCrypto.uuidToBytes(testUuid);
      expect(b.length, 16);
      expect(b[0], 0x84);
      expect(b[15], 0xed);
    });

    test('buildProtectedWrite khớp frame vector Python', () {
      final frame = BikeSessionCrypto.buildProtectedWrite(
        sessionKey: _hex(sessionKeyHex),
        counter: 7,
        characteristicUuid: testUuid,
        data: [0xAA, 0x55, 0x10],
      );
      expect(_hexTo(frame), '07000000aa5510948b3d10');
    });

    test('computeAuthResponse khớp vector THẬT từ btsnoop app gốc (fw 1.14.0)', () {
      final token = Gatt.pairingTokenForFirmware('1.14.0')!;
      expect(token, 'c97eb99d-c695-4b5f-8a99-7b24ff2a7980');

      var r = BikeSessionCrypto.computeAuthResponse(
        pairingToken: token,
        nonce15: _hex('2b4371f9d80e6cca87fe48790c34f4'),
      );
      expect(_hexTo(r), 'b950cdc50aeaeee33e86142717ae7f33');

      r = BikeSessionCrypto.computeAuthResponse(
        pairingToken: token,
        nonce15: _hex('0beb6afd43771d33b009f2f6c0d581'),
      );
      expect(_hexTo(r), '646720b851680b873873170de1dae378');

      r = BikeSessionCrypto.computeAuthResponse(
        pairingToken: token,
        nonce15: _hex('c6f8998126d88b3ba9de9ef35a5d59'),
      );
      expect(_hexTo(r), 'fc7ff0fc9d645e6a76a041757771d1cd');
    });

    test('computeAppAuthChallengeResponse khớp vector THẬT từ btsnoop conn2', () {
      final hashHex = BikeSessionCrypto.computeAppAuthChallengeResponse(
        challengeRaw: [0x6d, 0x41, 0x9f, 0x2f],
        password: '5bMO8m3wF9q3',
      );
      expect(
        hashHex,
        'da18e1345f09f5516e0b800238aef13ca8e1e9825c7dec6d2a7e59d38c901a4b',
      );
    });

    test('decryptProtectedRead + extractReadCounter + stale-tail slicing', () {
      final resp = _hex(
        '21435842b68adf3a05fd024d81f69951f171b5d84cedadee96907cb7a33c1ba7c6196a79efda79971d5c149c',
      );
      expect(BikeSessionCrypto.extractReadCounter(resp), 0x42584321);
      expect(BikeSessionCrypto.extractReadCounter([1, 2, 3]), -1);

      final plain = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: _hex(sessionKeyHex),
        characteristicUuid: testUuid,
        response: resp,
      );
      expect(plain.length, 40);
      expect(_hexTo(plain), _hexTo(Uint8List.fromList(List.generate(40, (i) => i))));

      expect(
        BikeSessionCrypto.decryptProtectedRead(
          sessionKey: _hex(sessionKeyHex),
          characteristicUuid: testUuid,
          response: [0x21, 0x43, 0x00],
        ),
        isEmpty,
      );

      final sliced = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: _hex(sessionKeyHex),
        characteristicUuid: testUuid,
        response: resp,
        expectedLength: 12,
      );
      expect(sliced.length, 12);
      expect(_hexTo(sliced), _hexTo(Uint8List.fromList(List.generate(12, (i) => i))));
    });
  });

  group('Firmware Version Token Resolution (1.14.0 / 1.14.1 / 1.15.0 / 1.16.0+)', () {
    test('Gatt.pairingTokenForFirmware tra cứu chính xác 1.14.0, 1.14.1, 1.15.0', () {
      expect(
        Gatt.pairingTokenForFirmware('1.14.0'),
        'c97eb99d-c695-4b5f-8a99-7b24ff2a7980',
      );
      expect(
        Gatt.pairingTokenForFirmware('1.14.1'),
        '0ba9c491-8f80-4f8b-b6ba-9b7b98dedd13',
      );
      expect(
        Gatt.pairingTokenForFirmware('1.15.0'),
        'a31a8671-0f23-4d54-9f7c-cc57a94bbff2',
      );
      // Trim và hỗ trợ tiền tố semver
      expect(
        Gatt.pairingTokenForFirmware(' 1.15.0-0305204 '),
        'a31a8671-0f23-4d54-9f7c-cc57a94bbff2',
      );
      expect(Gatt.defaultPairingToken, 'a31a8671-0f23-4d54-9f7c-cc57a94bbff2');
      // Firmware tương lai chưa biết -> null
      expect(Gatt.pairingTokenForFirmware('1.16.0'), isNull);
      expect(Gatt.pairingTokenForFirmware(''), isNull);
      expect(Gatt.pairingTokenForFirmware(null), isNull);
    });

    test('BleController.resolvePairingToken ưu tiên override > firmwareVersion và báo null cho 1.16.0 không override', () {
      expect(
        BleController.resolvePairingToken(firmwareVersion: '1.14.0'),
        'c97eb99d-c695-4b5f-8a99-7b24ff2a7980',
      );
      expect(
        BleController.resolvePairingToken(firmwareVersion: '1.14.1'),
        '0ba9c491-8f80-4f8b-b6ba-9b7b98dedd13',
      );
      expect(
        BleController.resolvePairingToken(firmwareVersion: '1.15.0'),
        'a31a8671-0f23-4d54-9f7c-cc57a94bbff2',
      );
      // Unknown future firmware without override -> null (surface clear error)
      expect(
        BleController.resolvePairingToken(firmwareVersion: '1.16.0'),
        isNull,
      );
      // Unknown future firmware WITH override -> uses override
      expect(
        BleController.resolvePairingToken(
          firmwareVersion: '1.16.0',
          overrideToken: '11111111-2222-3333-4444-555555555555',
        ),
        '11111111-2222-3333-4444-555555555555',
      );
      // Explicit token overrides everything
      expect(
        BleController.resolvePairingToken(
          explicitToken: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
          overrideToken: '11111111-2222-3333-4444-555555555555',
          firmwareVersion: '1.14.0',
        ),
        'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
      );
    });
  });

  group('Flow A & B Pre-Write Nonce, Strict Telemetry Oracle & Stale-Tail Slicing', () {
    test('Flow A: HKDF dùng pre-write nonce15 giải mã đúng Dashboard 41B; post-write nonce15 bị từ chối', () {
      final token115 = Gatt.pairingTokenForFirmware('1.15.0')!;
      const password = 'OwnerSecret12';
      final preWriteNonce15 = _hex('112233445566778899aabbccddeeff');
      final postWriteRotatedNonce15 = _hex('ffeeddccbbaa998877665544332211');

      // Bike derives sessionKey inside WRITE 5e9a2c71 using preWriteNonce15
      final bikeSk = BikeSessionCrypto.deriveSessionKey(
        pairingToken: token115,
        password: password,
        challenge: preWriteNonce15,
      );

      final dashPlain = _buildValidDashboard41B(voltage: 76.4, soc: 74, state: BikeState.drive.index);
      // Simulate NimBLE AttValue stale-tail (+9 garbage bytes after 41B)
      final wire1 = _encryptProtectedRead(
        sessionKey: bikeSk,
        counter: 0,
        characteristicUuid: Gatt.dashboardCharacteristic,
        plaintext: dashPlain,
        staleTail: [0xDE, 0xAD, 0xBE, 0xEF, 0x99, 0x88, 0x77, 0x66, 0x55],
      );
      final wire2 = _encryptProtectedRead(
        sessionKey: bikeSk,
        counter: 1,
        characteristicUuid: Gatt.dashboardCharacteristic,
        plaintext: dashPlain,
        staleTail: [0x11, 0x22, 0x33],
      );

      // Client derives with preWriteNonce15 -> matches bikeSk & passes strict oracle
      final dec1 = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: bikeSk,
        characteristicUuid: Gatt.dashboardCharacteristic,
        response: wire1,
        expectedLength: BleController.expectedLengthForUuid(Gatt.dashboardCharacteristic),
      );
      expect(dec1.length, 41);
      final c1 = BikeSessionCrypto.extractReadCounter(wire1);
      final c2 = BikeSessionCrypto.extractReadCounter(wire2);
      expect(
        BleController.isValidDecryptedDashboard(dec1, currentCounter: c1),
        isTrue,
      );
      final dec2 = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: bikeSk,
        characteristicUuid: Gatt.dashboardCharacteristic,
        response: wire2,
        expectedLength: 41,
      );
      expect(
        BleController.isValidDecryptedDashboard(
          dec2,
          previousCounter: c1,
          currentCounter: c2,
        ),
        isTrue,
      );

      // Buggy client deriving with post-write rotated nonce -> MUST fail strict oracle
      // EVEN THOUGH c2 != c1!
      final wrongSk = BikeSessionCrypto.deriveSessionKey(
        pairingToken: token115,
        password: password,
        challenge: postWriteRotatedNonce15,
      );
      final wrongDec = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: wrongSk,
        characteristicUuid: Gatt.dashboardCharacteristic,
        response: wire2,
        expectedLength: 41,
      );
      expect(
        BleController.isValidDecryptedDashboard(
          wrongDec,
          previousCounter: c1,
          currentCounter: c2,
        ),
        isFalse,
      );
    });

    test('Flow B: nonceB (exchange thứ 2 sau khi ghi password mới) mới là salt tạo sessionKey', () {
      final token115 = Gatt.pairingTokenForFirmware('1.15.0')!;
      const newPw = 'NewPairPass1';
      final nonceA = _hex('0102030405060708090a0b0c0d0e0f');
      final nonceB = _hex('a1a2a3a4a5a6a7a8a9aaabacadaeaf');

      final skA = BikeSessionCrypto.deriveSessionKey(
        pairingToken: token115,
        password: newPw,
        challenge: nonceA,
      );
      final skB = BikeSessionCrypto.deriveSessionKey(
        pairingToken: token115,
        password: newPw,
        challenge: nonceB,
      );
      expect(skA, isNot(equals(skB)));

      // Verify wire packet encrypted with skB decrypts cleanly with skB only
      final dashPlain = _buildValidDashboard41B(voltage: 74.2, soc: 58);
      final wire = _encryptProtectedRead(
        sessionKey: skB,
        counter: 0,
        characteristicUuid: Gatt.dashboardCharacteristic,
        plaintext: dashPlain,
      );
      final decB = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: skB,
        characteristicUuid: Gatt.dashboardCharacteristic,
        response: wire,
        expectedLength: 41,
      );
      expect(BleController.isValidDecryptedDashboard(decB, currentCounter: 0), isTrue);

      final decA = BikeSessionCrypto.decryptProtectedRead(
        sessionKey: skA,
        characteristicUuid: Gatt.dashboardCharacteristic,
        response: wire,
        expectedLength: 41,
      );
      expect(BleController.isValidDecryptedDashboard(decA, currentCounter: 0), isFalse);
    });

    test('Strict Telemetry Oracle từ chối điện áp ngoài [40,100], SoC > 100, state > 8, NaN, counter lùi', () {
      expect(
        BleController.isValidDecryptedDashboard(_buildValidDashboard41B(voltage: 39.9)),
        isFalse,
      );
      expect(
        BleController.isValidDecryptedDashboard(_buildValidDashboard41B(voltage: 100.1)),
        isFalse,
      );
      expect(
        BleController.isValidDecryptedDashboard(_buildValidDashboard41B(soc: 101)),
        isFalse,
      );
      expect(
        BleController.isValidDecryptedDashboard(_buildValidDashboard41B(state: 9)),
        isFalse,
      );
      expect(
        BleController.isValidDecryptedDashboard(_buildValidDashboard41B(speed: double.nan)),
        isFalse,
      );
      expect(
        BleController.isValidDecryptedDashboard(
          _buildValidDashboard41B(),
          previousCounter: 10,
          currentCounter: 9,
        ),
        isFalse,
      );
      expect(
        BleController.isValidDecryptedDashboard(
          _buildValidDashboard41B(),
          previousCounter: 10,
          currentCounter: 10,
        ),
        isTrue,
      );
    });

    test('expectedLengthForUuid chuẩn cho các characteristic Protected Read', () {
      expect(BleController.expectedLengthForUuid(Gatt.dashboardCharacteristic), 41);
      expect(BleController.expectedLengthForUuid(Gatt.vescSnapshotChar), 12);
      expect(BleController.expectedLengthForUuid(Gatt.logBufferStatsChar), 16);
      expect(BleController.expectedLengthForUuid(Gatt.powerProtectedChar), 2);
      expect(BleController.expectedLengthForUuid(Gatt.distanceChar), 2);
      expect(BleController.expectedLengthForUuid(Gatt.idlingTurnOffChar), 1);
      expect(BleController.expectedLengthForUuid(Gatt.vescProgrammingChar), 1);
      expect(BleController.expectedLengthForUuid(Gatt.chargingProfileChar), 1);
    });
  });

  group('Security: BleLogger Redaction & Secure Storage Migration', () {
    test('BleLogger.redactMap che toàn bộ password, pin, pairing token và session key (sk)', () {
      final redacted = BleLogger.redactMap({
        'firmware_version': '1.15.0',
        'password': 'secretPassword123',
        'new_password': 'newSecret456',
        'candidate_pw': 'cand789',
        'pin': '123456',
        'token': 'a31a8671-0f23-4d54-9f7c-cc57a94bbff2',
        'pairing_token': 'c97eb99d-c695-4b5f-8a99-7b24ff2a7980',
        'sk': sessionKeyHex,
        'session_key': sessionKeyHex,
        'key8': '1a405dead15ec46d',
        'nested': {
          'password': 'nestedPassword',
          'safe_metric': 42,
        },
      });

      expect(redacted['firmware_version'], '1.15.0');
      expect(redacted['password'], BleLogger.redactedValue);
      expect(redacted['new_password'], BleLogger.redactedValue);
      expect(redacted['candidate_pw'], BleLogger.redactedValue);
      expect(redacted['pin'], BleLogger.redactedValue);
      expect(redacted['token'], BleLogger.redactedValue);
      expect(redacted['pairing_token'], BleLogger.redactedValue);
      expect(redacted['sk'], BleLogger.redactedValue);
      expect(redacted['session_key'], BleLogger.redactedValue);
      expect(redacted['key8'], BleLogger.redactedValue);
      final nested = redacted['nested'] as Map<String, Object?>;
      expect(nested['password'], BleLogger.redactedValue);
      expect(nested['safe_metric'], 42);
    });

    test('VehicleStorageService tự migrate mật khẩu plaintext từ SharedPreferences sang Secure Storage và xóa bản plaintext', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      VehicleStorageService.instance.resetSecureStorageFallbackForTest();
      SharedPreferences.setMockInitialValues({
        'bike_password': 'legacy_global_pw',
        'bike_pwd_AA_BB_CC_DD_EE_FF': 'per_bike_secret',
        'saved_bikes_garage_v1': jsonEncode([
          {
            'id': 'AA:BB:CC:DD:EE:FF',
            'name': 'Quantum S1',
            'password': 'per_bike_secret',
            'isDefault': true,
          },
        ]),
      });

      final loaded = await VehicleStorageService.instance.loadSavedBikes();
      expect(loaded, hasLength(1));
      expect(
        await VehicleStorageService.instance.getBikePassword('AA:BB:CC:DD:EE:FF'),
        'per_bike_secret',
      );
      expect(
        await VehicleStorageService.instance.getAllStoredPasswords(),
        containsAll(['per_bike_secret', 'legacy_global_pw']),
      );

      // Xác minh bản plaintext đã bị xóa hoàn toàn khỏi SharedPreferences
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('bike_password'), isNull);
      expect(prefs.getString('bike_pwd_AA_BB_CC_DD_EE_FF'), isNull);
      final rawJson = prefs.getString('saved_bikes_garage_v1') ?? '';
      expect(rawJson.contains('per_bike_secret'), isFalse);

      // pairingTokenOverride round-trip
      await VehicleStorageService.instance
          .setPairingTokenOverride('12345678-1234-1234-1234-1234567890ab');
      expect(
        await VehicleStorageService.instance.getPairingTokenOverride(),
        '12345678-1234-1234-1234-1234567890ab',
      );
      await VehicleStorageService.instance.setPairingTokenOverride(null);
      expect(
        await VehicleStorageService.instance.getPairingTokenOverride(),
        isNull,
      );
    });
  });

  group('BlePermissions Android < 12 vs Android 12+', () {
    test('Android < 12 (API 30): chỉ yêu cầu locationWhenInUse, KHÔNG yêu cầu BLUETOOTH_CONNECT', () {
      expect(
        BlePermissions.evaluateAndroidPermissions(
          sdkInt: 30,
          scan: PermissionStatus.denied,
          connect: PermissionStatus.permanentlyDenied,
          location: PermissionStatus.granted,
        ),
        isTrue,
      );
      expect(
        BlePermissions.evaluateAndroidPermissions(
          sdkInt: 29,
          scan: PermissionStatus.granted,
          connect: PermissionStatus.granted,
          location: PermissionStatus.denied,
        ),
        isFalse,
      );
      expect(
        BlePermissions.evaluateAndroidPermanentlyDenied(
          sdkInt: 30,
          scan: PermissionStatus.permanentlyDenied,
          connect: PermissionStatus.permanentlyDenied,
          location: PermissionStatus.granted,
        ),
        isFalse,
      );
    });

    test('Android 12+ (API 31+): yêu cầu cả BLUETOOTH_SCAN và BLUETOOTH_CONNECT', () {
      expect(
        BlePermissions.evaluateAndroidPermissions(
          sdkInt: 31,
          scan: PermissionStatus.granted,
          connect: PermissionStatus.granted,
          location: PermissionStatus.denied,
        ),
        isTrue,
      );
      expect(
        BlePermissions.evaluateAndroidPermissions(
          sdkInt: 33,
          scan: PermissionStatus.granted,
          connect: PermissionStatus.denied,
          location: PermissionStatus.granted,
        ),
        isFalse,
      );
      expect(
        BlePermissions.evaluateAndroidPermanentlyDenied(
          sdkInt: 34,
          scan: PermissionStatus.granted,
          connect: PermissionStatus.permanentlyDenied,
          location: PermissionStatus.granted,
        ),
        isTrue,
      );
    });
  });
}
