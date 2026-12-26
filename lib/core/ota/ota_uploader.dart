// Bộ điều phối nạp BLE Fast OTA chuẩn Dat Bike (đơn bo & đa ECU).
// Tuân thủ chặt chẽ giao thức đã xác minh trên stock firmware 1.14.0 / 1.15.0:
// - Kiểm tra an toàn preflight (kết nối, xác thực, tốc độ < 0.5 km/h, không sạc, RAM >= 10KB, cảnh báo pin < 20%).
// - Tạm dừng polling dashboard, chuyển BLE ConnectionPriority.high, và luôn khôi phục trong `finally`.
// - Trình tự từng bo mạch: Protected Write 17B `START_OTA` -> checkStatus -> đợi 500ms -> ensureAuth -> checkStatus
//   -> 6B plain header -> checkStatus -> Raw DEFLATE (windowBits=11) chunk 244B + pacing 50 (NimBLE) / 5 (Bluedroid)
//   -> plain 7B `END_OTA` -> checkStatus (bỏ qua với MainPCB/VCU vì tự reboot ngắt BLE).
// - Trình tự đa ECU: PCU/Controller (hoãn verify hash) -> FrontPCB (+verify) -> verify PCU/Controller
//   -> BMS (+verify) -> MainPCB -> VCU.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../ble/ble_controller.dart';
import 'ota_codec.dart';
import 'ota_models.dart';
import 'ota_service.dart';

/// Giao diện trừu tượng hóa tầng truyền dẫn BLE cho OTA (dễ dàng mock trong unit test).
abstract class OtaBleTransport {
  bool get isConnected;
  bool get isAuthenticated;
  BikeModel get bikeModel;
  String? get firmwareVersion;
  double get currentSpeedKmh;
  int? get batterySocPct;
  bool get isCharging;

  Future<void> pausePollingForOta();
  Future<void> resumePollingAfterOta();
  Future<void> requestOtaConnectionPriority(bool high);
  Future<BikeMemoryInfo?> readMemoryInfo();
  Future<bool> readOtaStackIsNimble();
  Future<int> readOtaStatus(String charUuid);
  Future<void> writeOtaStart(String charUuid);
  Future<void> writeOtaRawChunk(String charUuid, Uint8List data);
  Future<Map<int, String>> readBoardHashSlots();
  Future<bool> ensureOtaAuthenticated({int maxAttempts = 40});
}

/// Adapter gắn [OtaBleTransport] trực tiếp vào [BleController].
class BleControllerOtaTransport implements OtaBleTransport {
  final BleController _controller;

  BleControllerOtaTransport(this._controller);

  @override
  bool get isConnected => _controller.isBleConnected;

  @override
  bool get isAuthenticated => _controller.isOtaAuthenticated;

  @override
  BikeModel get bikeModel => _controller.currentBikeModel;

  @override
  String? get firmwareVersion => _controller.currentFirmwareVersion;

  @override
  double get currentSpeedKmh => _controller.currentSpeedKmh;

  @override
  int? get batterySocPct => _controller.currentBatterySocPct;

  @override
  bool get isCharging => _controller.isBikeCharging;

  @override
  Future<void> pausePollingForOta() => _controller.pausePollingForOta();

  @override
  Future<void> resumePollingAfterOta() => _controller.resumePollingAfterOta();

  @override
  Future<void> requestOtaConnectionPriority(bool high) =>
      _controller.requestOtaConnectionPriority(high);

  @override
  Future<BikeMemoryInfo?> readMemoryInfo() => _controller.readMemoryInfo();

  @override
  Future<bool> readOtaStackIsNimble() => _controller.readOtaStackIsNimble();

  @override
  Future<int> readOtaStatus(String charUuid) =>
      _controller.readOtaStatus(charUuid);

  @override
  Future<void> writeOtaStart(String charUuid) =>
      _controller.writeOtaStart(charUuid);

  @override
  Future<void> writeOtaRawChunk(String charUuid, Uint8List data) =>
      _controller.writeOtaRawChunk(charUuid, data);

  @override
  Future<Map<int, String>> readBoardHashSlots() =>
      _controller.readBoardHashSlots();

  @override
  Future<bool> ensureOtaAuthenticated({int maxAttempts = 40}) =>
      _controller.ensureOtaAuthenticated(maxAttempts: maxAttempts);
}

/// Bộ nạp BLE Fast OTA cho cả bản phát hành Cloud và tệp cục bộ `.bin` / `.zip`.
class OtaUploader {
  final OtaBleTransport transport;
  final OtaService otaService;
  final Duration postStartDelay;
  final Duration hashPollInterval;
  final Duration hashPollTimeout;

  OtaUploader({
    required this.transport,
    OtaService? otaService,
    this.postStartDelay = const Duration(milliseconds: 500),
    this.hashPollInterval = const Duration(seconds: 1),
    this.hashPollTimeout = const Duration(seconds: 100),
  }) : otaService = otaService ?? OtaService();

  /// Kiểm tra toàn bộ điều kiện an toàn trước khi nạp firmware.
  Future<OtaPreflightCheck> runPreflightChecks({bool checkHeap = true}) async {
    final blockers = <String>[];
    final warnings = <String>[];
    BikeMemoryInfo? memoryInfo;

    if (!transport.isConnected) {
      blockers.add(
        'Xe chưa kết nối Bluetooth. Vui lòng kết nối xe trước khi nâng cấp firmware.',
      );
    } else if (!transport.isAuthenticated) {
      blockers.add(
        'Phiên BLE chưa được xác thực. Vui lòng hoàn tất xác thực (hoặc quẹt thẻ NFC) trước khi nâng cấp.',
      );
    }

    final speed = transport.currentSpeedKmh;
    if (speed >= 0.5) {
      blockers.add(
        'Xe đang di chuyển (${speed.toStringAsFixed(1)} km/h). '
        'Vui lòng dừng xe hoàn toàn và hạ chân chống trước khi nâng cấp.',
      );
    }

    if (transport.isCharging) {
      blockers.add(
        'Xe đang cắm sạc. Vui lòng rút sạc khỏi xe trước khi nâng cấp firmware.',
      );
    }

    final soc = transport.batterySocPct;
    if (soc != null && soc < 20) {
      warnings.add(
        'Dung lượng pin hiện thấp ($soc%). Khuyến nghị pin tối thiểu 20% để tránh mất nguồn giữa chừng.',
      );
    }

    if (checkHeap && transport.isConnected && transport.isAuthenticated) {
      try {
        memoryInfo = await transport.readMemoryInfo();
      } catch (_) {
        memoryInfo = null;
      }
      if (memoryInfo != null && memoryInfo.freeBytes < OtaCodec.minFreeHeapBytes) {
        blockers.add(
          'Bộ nhớ RAM trống trên bo mạch chính quá thấp '
          '(${memoryInfo.freeBytes} B < ${OtaCodec.minFreeHeapBytes} B). '
          'Vui lòng tắt rồi bật lại nguồn xe trước khi thử lại.',
        );
      } else if (memoryInfo == null) {
        warnings.add(
          'Không đọc được thông số bộ nhớ RAM (2c73e84e) từ ECU.',
        );
      }
    }

    return OtaPreflightCheck(
      ok: blockers.isEmpty,
      blockers: List.unmodifiable(blockers),
      warnings: List.unmodifiable(warnings),
      memoryInfo: memoryInfo,
    );
  }

  /// Đọc hash 7 ký tự của các bo mạch đang cài trên xe từ `73d50009`.
  Future<Map<int, String>> readInstalledBoardHashes() =>
      transport.readBoardHashSlots();

  /// Tải và nạp danh sách bo mạch từ [FirmwareRelease] theo đúng thứ tự đa ECU của Dat Bike.
  Future<void> uploadRelease({
    required FirmwareRelease release,
    required List<OtaBoardTarget> targets,
    void Function(OtaUploadProgress)? onProgress,
  }) async {
    final ordered = OtaBoardTarget.orderedFlashSequence(targets);
    if (ordered.isEmpty) {
      throw const OtaException('Chưa chọn bo mạch nào để nâng cấp.');
    }

    for (final board in ordered) {
      if (release.firmwareFor(board) == null) {
        throw OtaException(
          'Bản phát hành ${release.version} không có gói firmware cho ${board.displayName}.',
          board: board,
        );
      }
    }

    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.checkingSafety,
        totalBoards: ordered.length,
        message: 'Đang kiểm tra điều kiện an toàn trước khi nâng cấp...',
      ),
    );

    final preflight = await runPreflightChecks(checkHeap: true);
    if (!preflight.ok) {
      final err = preflight.blockers.join('\n');
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.failed,
          totalBoards: ordered.length,
          message: 'Không đạt điều kiện an toàn OTA.',
          error: err,
        ),
      );
      throw OtaException(err);
    }

    await transport.pausePollingForOta();
    try {
      await transport.requestOtaConnectionPriority(true);
      final isNimble = await transport.readOtaStackIsNimble();

      // Bước 1: Tải toàn bộ gói firmware cần nạp trước khi bắt đầu ghi BLE.
      final downloadedBytes = <OtaBoardTarget, Uint8List>{};
      for (var i = 0; i < ordered.length; i++) {
        final board = ordered[i];
        final fw = release.firmwareFor(board)!;
        onProgress?.call(
          OtaUploadProgress(
            stage: OtaStage.downloading,
            currentBoard: board,
            boardIndex: i + 1,
            totalBoards: ordered.length,
            progress: 0.0,
            message: 'Đang tải firmware ${board.displayName} (${release.version})...',
          ),
        );
        final file = await otaService.downloadBoard(
          fw,
          onProgress: (received, total) {
            final ratio = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
            onProgress?.call(
              OtaUploadProgress(
                stage: OtaStage.downloading,
                currentBoard: board,
                boardIndex: i + 1,
                totalBoards: ordered.length,
                progress: ratio,
                bytesSent: received,
                totalBytes: total > 0 ? total : 0,
                message: 'Đang tải firmware ${board.displayName}...',
              ),
            );
          },
        );
        downloadedBytes[board] = await file.readAsBytes();
      }

      // Bước 2: Nạp lần lượt theo thứ tự chuẩn Dat Bike và hoãn verify hash PCU/Controller tới sau FrontPCB.
      OtaBoardTarget? deferredPowerBoard;
      var deferredPowerBoardIndex = 0;
      var powerBoardVerified = false;

      Future<void> verifyDeferredPowerBoardIfPending() async {
        final powerBoard = deferredPowerBoard;
        if (powerBoard == null || powerBoardVerified) return;
        final fw = release.firmwareFor(powerBoard)!;
        await _verifyBoardHash(
          target: powerBoard,
          expectedRemoteHash: fw.hash,
          boardIndex: deferredPowerBoardIndex,
          totalBoards: ordered.length,
          onProgress: onProgress,
        );
        powerBoardVerified = true;
      }

      for (var i = 0; i < ordered.length; i++) {
        final target = ordered[i];
        final boardIndex = i + 1;
        final fw = release.firmwareFor(target)!;
        final rawBytes = downloadedBytes[target]!;

        // Nếu không có FrontPCB trong danh sách nạp, xác minh PCU/Controller trước khi nạp BMS/Main/VCU.
        if (target == OtaBoardTarget.bms ||
            target == OtaBoardTarget.mainPcb ||
            target == OtaBoardTarget.vcu) {
          await verifyDeferredPowerBoardIfPending();
        }

        await _flashSingleBoard(
          target: target,
          rawBytes: rawBytes,
          isNimble: isNimble,
          boardIndex: boardIndex,
          totalBoards: ordered.length,
          onProgress: onProgress,
        );

        if (target == OtaBoardTarget.pcu || target == OtaBoardTarget.controller) {
          deferredPowerBoard = target;
          deferredPowerBoardIndex = boardIndex;
        } else if (target == OtaBoardTarget.frontPcb) {
          await _verifyBoardHash(
            target: target,
            expectedRemoteHash: fw.hash,
            boardIndex: boardIndex,
            totalBoards: ordered.length,
            onProgress: onProgress,
          );
          await verifyDeferredPowerBoardIfPending();
        } else if (target == OtaBoardTarget.bms) {
          await _verifyBoardHash(
            target: target,
            expectedRemoteHash: fw.hash,
            boardIndex: boardIndex,
            totalBoards: ordered.length,
            onProgress: onProgress,
          );
        }
        // mainPcb & vcu tự khởi động lại ngay sau END_OTA và ngắt BLE -> bỏ qua hash poll.
      }

      // Trường hợp chỉ nạp riêng PCU hoặc Controller.
      await verifyDeferredPowerBoardIfPending();

      final rebootsMain = ordered.any((b) => b.rebootsImmediately);
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.completed,
          currentBoard: ordered.last,
          boardIndex: ordered.length,
          totalBoards: ordered.length,
          progress: 1.0,
          message: rebootsMain
              ? 'Nạp firmware hoàn tất! Xe đang tự khởi động lại (nếu kết nối lại lỗi, hãy quên thiết bị Bluetooth và ghép đôi lại).'
              : 'Nạp và xác minh firmware hoàn tất thành công!',
        ),
      );
    } catch (e) {
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.failed,
          totalBoards: ordered.length,
          message: 'Nâng cấp firmware thất bại.',
          error: '$e',
        ),
      );
      rethrow;
    } finally {
      try {
        await transport.requestOtaConnectionPriority(false);
      } catch (_) {}
      try {
        await transport.resumePollingAfterOta();
      } catch (_) {}
    }
  }

  /// Nạp một tệp firmware cục bộ (`.bin` hoặc `.zip` heatshrink) xuống bo mạch mục tiêu.
  Future<void> uploadLocalFile({
    required File file,
    required OtaBoardTarget target,
    String? expectedBinHash64,
    void Function(OtaUploadProgress)? onProgress,
  }) async {
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.checkingSafety,
        currentBoard: target,
        boardIndex: 1,
        totalBoards: 1,
        message: 'Đang kiểm tra tệp firmware và điều kiện an toàn...',
      ),
    );

    if (!await file.exists()) {
      const err = 'Tệp firmware cục bộ không tồn tại.';
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.failed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          message: err,
          error: err,
        ),
      );
      throw OtaException(err, board: target);
    }

    final rawBytes = await file.readAsBytes();
    if (rawBytes.isEmpty) {
      const err = 'Tệp firmware rỗng, không thể nạp.';
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.failed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          message: err,
          error: err,
        ),
      );
      throw OtaException(err, board: target);
    }

    // Với tệp .bin có truyền expectedBinHash64 -> kiểm tra ESP-IDF SHA-256.
    // Với .zip (controller/pcu heatshrink) -> TUYỆT ĐỐI không giải nén và không kiểm tra SHA-256.
    final cleanExpectedHash = expectedBinHash64?.trim();
    if (!target.isHeatshrinkZip &&
        cleanExpectedHash != null &&
        cleanExpectedHash.isNotEmpty) {
      if (!OtaCodec.verifyEspIdfBinHash(rawBytes, cleanExpectedHash)) {
        final err =
            'Tệp .bin cho ${target.displayName} không khớp mã SHA-256 ESP-IDF kỳ vọng.';
        onProgress?.call(
          OtaUploadProgress(
            stage: OtaStage.failed,
            currentBoard: target,
            boardIndex: 1,
            totalBoards: 1,
            message: err,
            error: err,
          ),
        );
        throw OtaException(err, board: target);
      }
    }

    final preflight = await runPreflightChecks(checkHeap: true);
    if (!preflight.ok) {
      final err = preflight.blockers.join('\n');
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.failed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          message: 'Không đạt điều kiện an toàn OTA.',
          error: err,
        ),
      );
      throw OtaException(err, board: target);
    }

    await transport.pausePollingForOta();
    try {
      await transport.requestOtaConnectionPriority(true);
      final isNimble = await transport.readOtaStackIsNimble();

      await _flashSingleBoard(
        target: target,
        rawBytes: rawBytes,
        isNimble: isNimble,
        boardIndex: 1,
        totalBoards: 1,
        onProgress: onProgress,
      );

      if (!target.rebootsImmediately &&
          cleanExpectedHash != null &&
          cleanExpectedHash.isNotEmpty) {
        await _verifyBoardHash(
          target: target,
          expectedRemoteHash: cleanExpectedHash,
          boardIndex: 1,
          totalBoards: 1,
          onProgress: onProgress,
        );
      }

      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.completed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          progress: 1.0,
          message: target.rebootsImmediately
              ? 'Đã nạp xong ${target.displayName}! Xe đang tự khởi động lại.'
              : 'Đã nạp xong ${target.displayName} thành công!',
        ),
      );
    } catch (e) {
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.failed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          message: 'Nạp firmware ${target.displayName} thất bại.',
          error: '$e',
        ),
      );
      rethrow;
    } finally {
      try {
        await transport.requestOtaConnectionPriority(false);
      } catch (_) {}
      try {
        await transport.resumePollingAfterOta();
      } catch (_) {}
    }
  }

  /// Quy trình nạp Fast OTA cho 1 bo mạch đúng theo #33 & #34.
  Future<void> _flashSingleBoard({
    required OtaBoardTarget target,
    required Uint8List rawBytes,
    required bool isNimble,
    required int boardIndex,
    required int totalBoards,
    void Function(OtaUploadProgress)? onProgress,
  }) async {
    final charUuid = target.otaCharUuid;
    final header6B = OtaCodec.buildHeaderPacket(rawBytes);
    final compressed = OtaCodec.compressFirmware(rawBytes);
    final chunks = OtaCodec.splitIntoChunks(
      compressed,
      chunkSize: OtaCodec.chunkSize,
    );
    final batchSize =
        isNimble ? OtaCodec.nimbleBatchSize : OtaCodec.bluedroidBatchSize;

    // 1. Gửi START_OTA (17-byte Protected Write HMAC via writeWithoutResponse).
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.startingOta,
        currentBoard: target,
        boardIndex: boardIndex,
        totalBoards: totalBoards,
        progress: 0.0,
        totalBytes: compressed.length,
        message: 'Đang khởi tạo OTA cho ${target.displayName}...',
      ),
    );
    await transport.writeOtaStart(charUuid);

    // 2. Kiểm tra trạng thái, đợi 500ms, đảm bảo xác thực, kiểm tra trạng thái lại.
    await _checkOtaStatus(target);
    if (postStartDelay > Duration.zero) {
      await Future<void>.delayed(postStartDelay);
    }
    final authed = await transport.ensureOtaAuthenticated(maxAttempts: 40);
    if (!authed) {
      throw OtaException(
        'Mất kết nối hoặc xác thực thất bại sau lệnh START_OTA cho ${target.displayName}.',
        board: target,
      );
    }
    await _checkOtaStatus(target);

    // 3. Gửi gói header 6 byte (PLAIN writeWithoutResponse) + kiểm tra trạng thái.
    await transport.writeOtaRawChunk(charUuid, header6B);
    await _checkOtaStatus(target);

    // 4. Truyền các chunk 244B đã nén Raw DEFLATE (windowBits=11) với nhịp batchSize (50 NimBLE / 5 Bluedroid).
    var bytesSent = 0;
    final stopwatch = Stopwatch()..start();

    for (var i = 0; i < chunks.length; i++) {
      final chunk = chunks[i];
      await transport.writeOtaRawChunk(charUuid, chunk);
      bytesSent += chunk.length;

      final isBatchBoundary = ((i + 1) % batchSize == 0);
      final isLastChunk = (i == chunks.length - 1);
      if (isBatchBoundary || isLastChunk) {
        await _checkOtaStatus(target);
      }

      final elapsedSec = stopwatch.elapsedMicroseconds / 1000000.0;
      final bps = elapsedSec > 0 ? bytesSent / elapsedSec : 0.0;
      onProgress?.call(
        OtaUploadProgress(
          stage: OtaStage.transferring,
          currentBoard: target,
          boardIndex: boardIndex,
          totalBoards: totalBoards,
          progress: compressed.isEmpty
              ? 1.0
              : (bytesSent / compressed.length).clamp(0.0, 1.0),
          bytesSent: bytesSent,
          totalBytes: compressed.length,
          bytesPerSecond: bps,
          message:
              'Đang truyền dữ liệu ${target.displayName} (${i + 1}/${chunks.length} gói)...',
        ),
      );
    }

    // 5. Gửi END_OTA (PLAIN 7-byte ASCII 'END_OTA').
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.finalizing,
        currentBoard: target,
        boardIndex: boardIndex,
        totalBoards: totalBoards,
        progress: 1.0,
        bytesSent: compressed.length,
        totalBytes: compressed.length,
        message: 'Đang hoàn tất ghi firmware cho ${target.displayName}...',
      ),
    );
    await transport.writeOtaRawChunk(
      charUuid,
      Uint8List.fromList(utf8.encode(OtaCodec.endOtaCommand)),
    );

    // Với bo mạch không tự reboot ngay (Controller/PCU/LCD/BMS), kiểm tra status sau END_OTA.
    if (!target.rebootsImmediately) {
      await _checkOtaStatus(target);
    }
  }

  /// Đọc trạng thái OTA từ characteristic bo mạch; ném [OtaException] nếu `status > 1`.
  Future<void> _checkOtaStatus(OtaBoardTarget target) async {
    final status = await transport.readOtaStatus(target.otaCharUuid);
    if (status > OtaCodec.statusInProgress) {
      throw OtaException(
        OtaCodec.statusErrorMessage(status, board: target),
        statusCode: status,
        board: target,
      );
    }
  }

  /// Poll manifest `73d50009` mỗi [_hashPollInterval] tối đa [_hashPollTimeout]
  /// cho tới khi `expectedRemoteHash.toLowerCase().startsWith(bikeHash7)`.
  Future<void> _verifyBoardHash({
    required OtaBoardTarget target,
    required String? expectedRemoteHash,
    required int boardIndex,
    required int totalBoards,
    void Function(OtaUploadProgress)? onProgress,
  }) async {
    final cleanRemote = (expectedRemoteHash ?? '').trim().toLowerCase();
    if (cleanRemote.isEmpty) return;

    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.verifyingHash,
        currentBoard: target,
        boardIndex: boardIndex,
        totalBoards: totalBoards,
        progress: 1.0,
        message: 'Đang xác minh mã hash sau nạp cho ${target.displayName}...',
      ),
    );

    final deadline = DateTime.now().add(hashPollTimeout);
    var attempts = 0;
    while (true) {
      attempts++;
      try {
        final slots = await transport.readBoardHashSlots();
        final installed = slots[target.manifestSlot] ?? '';
        if (OtaCodec.matchesInstalledHash(
          installedHash7: installed,
          remoteHash: cleanRemote,
        )) {
          return;
        }
      } catch (_) {
        // Cho phép lỗi đọc tạm thời trong lúc bo mạch phụ đang khởi động lại.
      }

      final now = DateTime.now();
      if (!now.isBefore(deadline) && attempts > 0) {
        throw OtaException(
          'Hết thời gian xác minh mã hash firmware cho ${target.displayName} '
          'sau ${hashPollTimeout.inSeconds} giây.',
          board: target,
        );
      }

      if (hashPollInterval > Duration.zero) {
        await Future<void>.delayed(hashPollInterval);
      } else {
        // Khi test dùng interval 0, giới hạn số vòng tránh treo vô hạn nếu mock không đổi hash.
        if (attempts >= 100) {
          throw OtaException(
            'Hết thời gian xác minh mã hash firmware cho ${target.displayName}.',
            board: target,
          );
        }
      }
    }
  }
}
