// Mô hình dữ liệu cho giao thức BLE Fast OTA của Dat Bike.
// Đã xác minh byte-for-byte với stock firmware 1.14.0 / 1.15.0 và app gốc v4.5.0.

import '../ble/gatt.dart';
import '../models/bike_model_profile.dart';

/// Bo mạch mục tiêu hỗ trợ nạp Fast OTA qua BLE (`5b6d1069`).
enum OtaBoardTarget {
  vcu,
  mainPcb,
  frontPcb,
  bms,
  controller,
  pcu;

  /// Khóa JSON trong trường `firmwares` từ `https://vms.dat.bike/api/v1/firmware`.
  String get apiKey {
    switch (this) {
      case OtaBoardTarget.vcu:
        return 'vcu';
      case OtaBoardTarget.mainPcb:
        return 'mainPcb';
      case OtaBoardTarget.frontPcb:
        return 'lcd';
      case OtaBoardTarget.bms:
        return 'bms';
      case OtaBoardTarget.controller:
        return 'controller';
      case OtaBoardTarget.pcu:
        return 'pcu';
    }
  }

  /// Tên hiển thị tiếng Việt của bo mạch.
  String get displayName {
    switch (this) {
      case OtaBoardTarget.vcu:
        return 'VCU (Trung tâm)';
      case OtaBoardTarget.mainPcb:
        return 'MainPCB';
      case OtaBoardTarget.frontPcb:
        return 'Màn hình (LCD)';
      case OtaBoardTarget.bms:
        return 'Pin (BMS)';
      case OtaBoardTarget.controller:
        return 'Động cơ (VESC)';
      case OtaBoardTarget.pcu:
        return 'PCU';
    }
  }

  /// Characteristic UUID trong `FAST_OTA_SERVICE` (`5b6d1069`) tương ứng bo mạch.
  String get otaCharUuid {
    switch (this) {
      case OtaBoardTarget.vcu:
      case OtaBoardTarget.mainPcb:
        return Gatt.otaMainFirmwareChar;
      case OtaBoardTarget.frontPcb:
        return Gatt.otaFrontFirmwareChar;
      case OtaBoardTarget.bms:
        return Gatt.otaBmsFirmwareChar;
      case OtaBoardTarget.controller:
      case OtaBoardTarget.pcu:
        return Gatt.otaControllerFirmwareChar;
    }
  }

  /// Vị trí slot trong chuỗi manifest `73d50009` (`id1-id3-id2-id4` -> `0..3`).
  int get manifestSlot {
    switch (this) {
      case OtaBoardTarget.vcu:
      case OtaBoardTarget.mainPcb:
        return 0;
      case OtaBoardTarget.frontPcb:
        return 1;
      case OtaBoardTarget.bms:
        return 2;
      case OtaBoardTarget.controller:
      case OtaBoardTarget.pcu:
        return 3;
    }
  }

  /// `true` cho bo mạch dùng gói `.zip` heatshrink (KHÔNG giải nén, KHÔNG kiểm tra SHA-256 ESP-IDF).
  bool get isHeatshrinkZip =>
      this == OtaBoardTarget.controller || this == OtaBoardTarget.pcu;

  /// `true` cho bo mạch trung tâm (`vcu` / `mainPcb`) tự khởi động lại ngay sau `END_OTA` và ngắt BLE.
  bool get rebootsImmediately =>
      this == OtaBoardTarget.vcu || this == OtaBoardTarget.mainPcb;

  /// Ánh xạ từ khóa JSON (`vcu`, `mainPcb`, `lcd`, `bms`, `controller`, `pcu`) sang [OtaBoardTarget].
  static OtaBoardTarget? fromApiKey(String key) {
    switch (key.trim().toLowerCase()) {
      case 'vcu':
        return OtaBoardTarget.vcu;
      case 'mainpcb':
      case 'main':
        return OtaBoardTarget.mainPcb;
      case 'lcd':
      case 'frontpcb':
      case 'front':
        return OtaBoardTarget.frontPcb;
      case 'bms':
      case 'bmspcb':
        return OtaBoardTarget.bms;
      case 'controller':
      case 'controllerpcb':
      case 'vesc':
        return OtaBoardTarget.controller;
      case 'pcu':
        return OtaBoardTarget.pcu;
      default:
        return null;
    }
  }

  /// Danh sách bo mạch được hỗ trợ theo từng biến thể model xe (`getModelSpec` app gốc).
  static List<OtaBoardTarget> supportedForModel(BikeModel model) {
    switch (model) {
      case BikeModel.w200:
        return const [OtaBoardTarget.mainPcb];
      case BikeModel.w200b:
      case BikeModel.wPlus:
        return const [OtaBoardTarget.mainPcb, OtaBoardTarget.frontPcb];
      case BikeModel.qt:
        return const [
          OtaBoardTarget.mainPcb,
          OtaBoardTarget.frontPcb,
          OtaBoardTarget.bms,
          OtaBoardTarget.controller,
        ];
      case BikeModel.qtS1:
      case BikeModel.qtS2:
      case BikeModel.qtS2_3kw:
      case BikeModel.qtS3:
      case BikeModel.qtS3_3kw:
        return const [
          OtaBoardTarget.vcu,
          OtaBoardTarget.bms,
          OtaBoardTarget.controller,
        ];
      case BikeModel.eraE1:
      case BikeModel.eraE2:
        return const [
          OtaBoardTarget.vcu,
          OtaBoardTarget.bms,
          OtaBoardTarget.pcu,
        ];
    }
  }

  /// Thứ tự nạp chuẩn của Dat Bike:
  /// `pcu` / `controller` -> `frontPcb` -> `bms` -> `mainPcb` -> `vcu`.
  static List<OtaBoardTarget> orderedFlashSequence(
    Iterable<OtaBoardTarget> targets,
  ) {
    const canonicalOrder = [
      OtaBoardTarget.pcu,
      OtaBoardTarget.controller,
      OtaBoardTarget.frontPcb,
      OtaBoardTarget.bms,
      OtaBoardTarget.mainPcb,
      OtaBoardTarget.vcu,
    ];
    final set = targets.toSet();
    return [
      for (final board in canonicalOrder)
        if (set.contains(board)) board,
    ];
  }

  /// Nhận diện bo mạch mục tiêu từ tiền tố tên tệp (`vcu`, `main`, `lcd`, `bms`, `controller`, `pcu`).
  static OtaBoardTarget? detectFromFilename(
    String filename, {
    BikeModel? model,
  }) {
    final trimmed = filename.trim();
    if (trimmed.isEmpty) return null;
    final basename = trimmed.split(RegExp(r'[/\\]')).last.trim().toLowerCase();
    if (basename.isEmpty) return null;

    if (basename.startsWith('vcu')) return OtaBoardTarget.vcu;
    if (basename.startsWith('main')) return OtaBoardTarget.mainPcb;
    if (basename.startsWith('lcd') || basename.startsWith('front')) {
      return OtaBoardTarget.frontPcb;
    }
    if (basename.startsWith('bms')) return OtaBoardTarget.bms;
    if (basename.startsWith('controller') || basename.startsWith('vesc')) {
      return OtaBoardTarget.controller;
    }
    if (basename.startsWith('pcu')) return OtaBoardTarget.pcu;
    return null;
  }
}

/// Thông tin gói firmware của từng bo mạch trong bản phát hành cloud.
class BoardFirmware {
  final String board;
  final OtaBoardTarget? target;
  final String location;
  final String? revision;
  final String? hash;

  const BoardFirmware({
    required this.board,
    this.target,
    required this.location,
    this.revision,
    this.hash,
  });

  /// 7 ký tự hex chữ thường đầu tiên của [hash] để đối chiếu với manifest `73d50009`.
  String get shortHash7 {
    final h = (hash ?? '').trim().toLowerCase();
    if (h.isEmpty) return '';
    return h.length > 7 ? h.substring(0, 7) : h;
  }

  /// Phần mở rộng tệp giữ nguyên theo URL tải về (`.bin` hoặc `.zip`).
  String get fileExtension {
    final uri = Uri.tryParse(location.trim());
    final path = (uri?.path ?? location).toLowerCase();
    if (path.endsWith('.zip')) return '.zip';
    if (path.endsWith('.bin')) return '.bin';
    if (target?.isHeatshrinkZip == true) return '.zip';
    return '.bin';
  }

  factory BoardFirmware.fromJson(String boardKey, Map<String, dynamic> json) {
    final target = OtaBoardTarget.fromApiKey(boardKey);
    return BoardFirmware(
      board: boardKey,
      target: target,
      location: (json['location'] as String? ?? '').trim(),
      revision: (json['revision'] as String?)?.trim(),
      hash: (json['hash'] as String?)?.trim(),
    );
  }
}

/// Nguồn dữ liệu danh mục bản phát hành firmware.
enum FirmwareCatalogSource {
  /// Lấy trực tiếp từ API `https://vms.dat.bike/api/v1/firmware`.
  vmsApi,

  /// Dùng danh mục chính hãng đã xác minh (tải trực tiếp file gốc từ S3 Dat Bike)
  /// khi API `vms.dat.bike` yêu cầu phiên đăng nhập (`HTTP 401/403`).
  officialS3Catalog,
}

/// Thông tin bản phát hành firmware từ `GET https://vms.dat.bike/api/v1/firmware`.
class FirmwareRelease {
  final String version;
  final String releaseNote;
  final bool isBeta;
  final bool isDev;
  final Map<String, BoardFirmware> firmwares;
  final FirmwareCatalogSource source;
  final String? sourceNotice;

  const FirmwareRelease({
    required this.version,
    required this.releaseNote,
    this.isBeta = false,
    this.isDev = false,
    required this.firmwares,
    this.source = FirmwareCatalogSource.vmsApi,
    this.sourceNotice,
  });

  /// Ghi chú phát hành đã làm sạch thẻ HTML `<br>` để hiển thị tự nhiên trên UI.
  String get displayReleaseNote => releaseNote
      .replaceAll(RegExp(r'<br\s*/?>\s*\n?', caseSensitive: false), '\n')
      .trim();

  /// Tra cứu [BoardFirmware] theo [OtaBoardTarget].
  BoardFirmware? firmwareFor(OtaBoardTarget target) => firmwares[target.apiKey];

  factory FirmwareRelease.fromJson(
    Map<String, dynamic> json, {
    bool isBeta = false,
    bool isDev = false,
    FirmwareCatalogSource source = FirmwareCatalogSource.vmsApi,
    String? sourceNotice,
  }) {
    final rawFirmwares = json['firmwares'];
    final parsed = <String, BoardFirmware>{};
    if (rawFirmwares is Map) {
      for (final entry in rawFirmwares.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (value is Map<String, dynamic>) {
          parsed[key] = BoardFirmware.fromJson(key, value);
        } else if (value is Map) {
          parsed[key] = BoardFirmware.fromJson(
            key,
            Map<String, dynamic>.from(value),
          );
        }
      }
    }
    return FirmwareRelease(
      version: (json['version'] as String? ?? '').trim(),
      releaseNote: (json['releaseNote'] as String? ?? '').trim(),
      isBeta: isBeta,
      isDev: isDev,
      firmwares: Map.unmodifiable(parsed),
      source: source,
      sourceNotice: sourceNotice,
    );
  }
}

/// Thông tin bộ nhớ RAM heap ECU đọc từ `2c73e84e` (`MEMORY_INFO_UUID`, 16B = 4×u32le).
class BikeMemoryInfo {
  final int totalBytes;
  final int freeBytes;
  final int minFreeBytes;
  final int largestFreeBlockBytes;

  const BikeMemoryInfo({
    required this.totalBytes,
    required this.freeBytes,
    required this.minFreeBytes,
    required this.largestFreeBlockBytes,
  });

  @override
  String toString() =>
      'BikeMemoryInfo(total=$totalBytes, free=$freeBytes, minFree=$minFreeBytes, largest=$largestFreeBlockBytes)';
}

/// Các giai đoạn của quy trình nạp Fast OTA.
enum OtaStage {
  idle,
  checkingSafety,
  downloading,
  startingOta,
  transferring,
  finalizing,
  verifyingHash,
  completed,
  failed,
}

/// Ảnh chụp tiến trình nạp OTA gửi liên tục về giao diện.
/// [boardIndex] đánh số 1-based (`1..totalBoards`) khi đang nạp bo mạch, `0` khi ở trạng thái khởi tạo/kiểm tra chung.
class OtaUploadProgress {
  final OtaStage stage;
  final OtaBoardTarget? currentBoard;
  final int boardIndex;
  final int totalBoards;
  final double progress;
  final int bytesSent;
  final int totalBytes;
  final double bytesPerSecond;
  final String message;
  final String? error;

  const OtaUploadProgress({
    required this.stage,
    this.currentBoard,
    this.boardIndex = 0,
    this.totalBoards = 0,
    this.progress = 0.0,
    this.bytesSent = 0,
    this.totalBytes = 0,
    this.bytesPerSecond = 0.0,
    required this.message,
    this.error,
  });
}

/// Kết quả kiểm tra an toàn trước khi bắt đầu nạp OTA.
class OtaPreflightCheck {
  final bool ok;
  final List<String> blockers;
  final List<String> warnings;
  final BikeMemoryInfo? memoryInfo;

  const OtaPreflightCheck({
    required this.ok,
    this.blockers = const [],
    this.warnings = const [],
    this.memoryInfo,
  });
}

/// Ngoại lệ mô tả rõ ràng nguyên nhân dừng/lỗi trong quy trình OTA.
class OtaException implements Exception {
  final String message;
  final int? statusCode;
  final OtaBoardTarget? board;

  const OtaException(this.message, {this.statusCode, this.board});

  @override
  String toString() => message;
}
