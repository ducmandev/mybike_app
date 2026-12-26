// Bộ mã hóa/giải mã giao thức BLE Fast OTA của Dat Bike.
// Bao gồm: CRC-16/XMODEM, header 6 byte (0xCC flag), Raw DEFLATE windowBits=11
// tương thích bộ đệm vòng 2KB (0x800) của ESP32 ROM `tinfl_decompress`,
// kiểm tra SHA-256 gắn đuôi 32 byte của ESP-IDF `.bin`, và parser manifest `73d50009`.

import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'ota_models.dart';

class OtaCodec {
  OtaCodec._();

  /// Kích thước mỗi gói ghi BLE `writeWithoutResponse` (FastUpgrade chunk size).
  static const int chunkSize = 244;

  /// Số chunk mỗi nhịp kiểm tra trạng thái OTA trên NimBLE (`e0b2b4b4 >= 1`).
  static const int nimbleBatchSize = 50;

  /// Số chunk mỗi nhịp kiểm tra trạng thái OTA trên Bluedroid (`e0b2b4b4 < 1`).
  static const int bluedroidBatchSize = 5;

  /// Cửa sổ Raw DEFLATE bắt buộc (`2^11 = 2048 B = 0x800`) khớp ring buffer `tinfl_decompress` trên ESP32/ESP32-S3.
  static const int deflateWindowBits = 11;

  /// Bit cờ nén ở byte cao nhất của header 4 byte big-endian.
  static const int compressedHeaderFlag = 0xCC000000;

  /// Ngưỡng RAM heap trống tối thiểu trên ECU (`2c73e84e`) trước khi cho phép nạp OTA.
  static const int minFreeHeapBytes = 10000;

  static const String startOtaCommand = 'START_OTA';
  static const String endOtaCommand = 'END_OTA';

  // Mã trạng thái `BLEOta->otaStatus` đọc từ characteristic bo mạch mục tiêu.
  static const int statusNone = 0;
  static const int statusInProgress = 1;
  static const int statusStartFailed = 2;
  static const int statusEndFailed = 3;
  static const int statusWriteFailed = 4;

  static final RegExp _sha256Hex64Pattern = RegExp(r'^[0-9a-fA-F]{64}$');

  /// Bảng tra 256 phần tử cho CRC-16/XMODEM (poly `0x1021`, MSB-first, không reflect).
  static final Uint16List _crc16Table = _buildCrc16Table();

  static Uint16List _buildCrc16Table() {
    final table = Uint16List(256);
    for (var i = 0; i < 256; i++) {
      var crc = i << 8;
      for (var bit = 0; bit < 8; bit++) {
        if ((crc & 0x8000) != 0) {
          crc = ((crc << 1) ^ 0x1021) & 0xFFFF;
        } else {
          crc = (crc << 1) & 0xFFFF;
        }
      }
      table[i] = crc;
    }
    return table;
  }

  /// Tính CRC-16/XMODEM (poly `0x1021`, init `0x0000`, MSB-first, no reflect, xorout `0x0000`).
  /// Vector kiểm chuẩn: `crc16Xmodem(utf8.encode("123456789")) == 0x31C3`.
  static int crc16Xmodem(List<int> bytes) {
    var crc = 0x0000;
    for (var i = 0; i < bytes.length; i++) {
      final idx = ((crc >> 8) ^ (bytes[i] & 0xFF)) & 0xFF;
      crc = ((crc << 8) ^ _crc16Table[idx]) & 0xFFFF;
    }
    return crc;
  }

  /// Tạo gói header 6 byte cho bước #3 của Fast OTA:
  /// - `[0..3]`: `uint32 BE` = `(rawLen | 0xCC000000)`
  /// - `[4..5]`: `uint16 BE` = `crc16Xmodem(rawBytes)` tính trên dữ liệu GỐC chưa nén.
  static Uint8List buildHeaderPacket(Uint8List rawBytes) {
    if (rawBytes.isEmpty) {
      throw const OtaException('Dữ liệu firmware rỗng, không thể tạo header OTA.');
    }
    if (rawBytes.length > 0x00FFFFFF) {
      throw OtaException(
        'Kích thước firmware vượt quá giới hạn 16 MB (${rawBytes.length} byte).',
      );
    }
    final header = Uint8List(6);
    final bd = ByteData.sublistView(header);
    final word = (rawBytes.length | compressedHeaderFlag) & 0xFFFFFFFF;
    final crc = crc16Xmodem(rawBytes);
    bd.setUint32(0, word, Endian.big);
    bd.setUint16(4, crc, Endian.big);
    return header;
  }

  /// Nén Raw DEFLATE (RFC 1951, KHÔNG header zlib/gzip) với `windowBits = 11` (ring buffer 2KB).
  static Uint8List compressFirmware(Uint8List rawBytes) {
    if (rawBytes.isEmpty) {
      throw const OtaException('Dữ liệu firmware rỗng, không thể nén OTA.');
    }
    final encoder = ZLibEncoder(raw: true, windowBits: deflateWindowBits);
    return Uint8List.fromList(encoder.convert(rawBytes));
  }

  /// Giải nén Raw DEFLATE (`windowBits = 11`) — dùng để kiểm chứng toàn vẹn/unit test.
  static Uint8List decompressFirmware(Uint8List compressedBytes) {
    final decoder = ZLibDecoder(raw: true, windowBits: deflateWindowBits);
    return Uint8List.fromList(decoder.convert(compressedBytes));
  }

  /// Chia mảng byte thành các chunk cố định (mặc định 244 byte).
  static List<Uint8List> splitIntoChunks(
    Uint8List data, {
    int chunkSize = OtaCodec.chunkSize,
  }) {
    if (chunkSize <= 0) {
      throw ArgumentError.value(chunkSize, 'chunkSize', 'Phải lớn hơn 0');
    }
    if (data.isEmpty) return const [];
    final chunks = <Uint8List>[];
    for (var offset = 0; offset < data.length; offset += chunkSize) {
      final end = (offset + chunkSize < data.length)
          ? offset + chunkSize
          : data.length;
      chunks.add(Uint8List.fromList(data.sublist(offset, end)));
    }
    return chunks;
  }

  /// Kiểm tra chuỗi có đúng định dạng SHA-256 64 ký tự hex hay không.
  static bool isSha256Hex64(String? value) {
    if (value == null) return false;
    return _sha256Hex64Pattern.hasMatch(value.trim());
  }

  /// Giải mã chuỗi hex độ dài chẵn thành mảng byte.
  static Uint8List hexDecode(String hex) {
    final clean = hex.trim();
    if (clean.length.isOdd) {
      throw FormatException('Chuỗi hex có độ dài lẻ: ${clean.length}');
    }
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// So sánh hằng số hai mảng byte.
  static bool bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Xác minh mã SHA-256 gắn đuôi 32 byte theo chuẩn ESP-IDF cho tệp `.bin` (`vcu`, `mainPcb`, `lcd`, `bms`):
  /// `raw.length > 32 && sha256(raw[:-32]) == expectedHex && raw[-32:] == hexDecode(expectedHex)`.
  /// Lưu ý: KHÔNG bao giờ áp dụng cho `.zip` (`controller`/`pcu` heatshrink).
  static bool verifyEspIdfBinHash(Uint8List raw, String expectedHex) {
    if (raw.length <= 32) return false;
    final cleanHex = expectedHex.trim().toLowerCase();
    if (!isSha256Hex64(cleanHex)) return false;

    final body = Uint8List.sublistView(raw, 0, raw.length - 32);
    final trailer = Uint8List.sublistView(raw, raw.length - 32);
    final computed = sha256.convert(body).bytes;
    final expectedBytes = hexDecode(cleanHex);
    return bytesEqual(computed, expectedBytes) &&
        bytesEqual(trailer, expectedBytes);
  }

  /// Tính chuỗi 64-hex SHA-256 của phần thân `raw[:-32]` cho tệp ESP-IDF `.bin`.
  static String? computeEspIdfBinHashHex(Uint8List raw) {
    if (raw.length <= 32) return null;
    final body = Uint8List.sublistView(raw, 0, raw.length - 32);
    return sha256.convert(body).toString().toLowerCase();
  }

  /// Phân tích chuỗi manifest `73d50009`:
  /// - 4-board mode: `id1-id3-id2-id4` (`0=Main/VCU, 1=LCD, 2=BMS, 3=Controller/PCU`)
  /// - 2-board mode: `id1-id3` (`0=Main/VCU, 1=LCD`, slot `2,3` = `''`)
  /// - `'#'` -> `''`, chuẩn hóa chữ thường và cắt tối đa 7 ký tự.
  static Map<int, String> parseBoardManifest(String? manifest) {
    final slots = <int, String>{0: '', 1: '', 2: '', 3: ''};
    if (manifest == null) return slots;
    final cleaned = manifest.replaceAll('\x00', '').trim();
    if (cleaned.isEmpty) return slots;

    final parts = cleaned.split('-');
    final limit = parts.length < 4 ? parts.length : 4;
    for (var i = 0; i < limit; i++) {
      final token = parts[i].trim();
      if (token.isEmpty || token == '#') {
        slots[i] = '';
      } else {
        final lower = token.toLowerCase();
        slots[i] = lower.length > 7 ? lower.substring(0, 7) : lower;
      }
    }
    return slots;
  }

  /// Đối chiếu hash 7 ký tự đang cài trên xe (`73d50009`) với hash bản phát hành cloud.
  static bool matchesInstalledHash({
    required String? installedHash7,
    required String? remoteHash,
  }) {
    final inst = (installedHash7 ?? '').trim().toLowerCase();
    final rem = (remoteHash ?? '').trim().toLowerCase();
    if (inst.isEmpty || rem.isEmpty) return false;
    return rem.startsWith(inst);
  }

  /// Giải mã trạng thái OTA (4 byte `int32 LE`, trả `0` nếu rỗng).
  static int parseOtaStatusBytes(List<int> raw) {
    if (raw.isEmpty) return statusNone;
    if (raw.length >= 4) {
      return ByteData.sublistView(Uint8List.fromList(raw))
          .getInt32(0, Endian.little);
    }
    final padded = Uint8List(4);
    for (var i = 0; i < raw.length; i++) {
      padded[i] = raw[i] & 0xFF;
    }
    return ByteData.sublistView(padded).getInt32(0, Endian.little);
  }

  /// Giải mã cờ stack BLE từ `e0b2b4b4` (`int32 LE >= 1` => NimBLE).
  static bool parseStackIsNimbleBytes(List<int> raw) =>
      parseOtaStatusBytes(raw) >= 1;

  /// Giải mã 16 byte đã giải mật từ `2c73e84e` (`MEMORY_INFO_UUID`: 4×u32le).
  static BikeMemoryInfo? parseMemoryInfo(Uint8List decrypted16) {
    if (decrypted16.length < 16) return null;
    final bd = ByteData.sublistView(decrypted16, 0, 16);
    return BikeMemoryInfo(
      totalBytes: bd.getUint32(0, Endian.little),
      freeBytes: bd.getUint32(4, Endian.little),
      minFreeBytes: bd.getUint32(8, Endian.little),
      largestFreeBlockBytes: bd.getUint32(12, Endian.little),
    );
  }

  /// Thông báo lỗi tiếng Việt tương ứng mã `BLEOta->otaStatus > 1`.
  static String statusErrorMessage(int status, {OtaBoardTarget? board}) {
    final boardLabel = board?.displayName ?? 'bo mạch';
    switch (status) {
      case statusStartFailed:
        return 'Không thể khởi tạo OTA trên $boardLabel (START_FAILED = 2). '
            'Kiểm tra bộ nhớ RAM trống hoặc kết nối CAN nội bộ của xe.';
      case statusEndFailed:
        return 'Lỗi hoàn tất và xác thực bản ghi OTA trên $boardLabel (END_FAILED = 3).';
      case statusWriteFailed:
        return 'Lỗi ghi gói dữ liệu OTA xuống $boardLabel (WRITE_FAILED = 4).';
      default:
        return 'Quá trình nạp OTA trên $boardLabel bị gián đoạn (mã trạng thái = $status).';
    }
  }
}
