// Màn hình Cập nhật Firmware (Fast OTA qua BLE) — Thiết kế Kinetic Stitch EV.
// Hỗ trợ 2 chế độ:
//   1. Cập nhật chính hãng từ Cloud (`vms.dat.bike` — kênh Prod / Beta / Dev).
//   2. Nạp file cục bộ (`.bin` ESP32 / `.zip` heatshrink gửi nguyên bản không giải nén).
// Tuân thủ đầy đủ kiểm tra an toàn trước khi nạp (xe dừng 0 km/h, rút sạc, pin >= 20%,
// RAM ECU >= 10 KB), chặn thoát màn hình khi đang flash và hướng dẫn ghép đôi lại sau reboot.

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/ble/ble_controller.dart';
import '../../core/ota/ota_models.dart';
import '../../core/ota/ota_service.dart';
import '../../core/ota/ota_uploader.dart';
import '../../ui/app_theme.dart';
import '../../ui/widgets.dart';

enum _OtaChannel { prod, beta, dev }

enum _OtaMode { cloud, local }

class OtaScreen extends ConsumerStatefulWidget {
  /// Optional injected [OtaService] (dùng cho kiểm thử đơn vị / widget test).
  final OtaService? otaService;

  /// Optional injected [OtaBleTransport] (nếu null sẽ lấy từ `bleProvider`).
  final OtaBleTransport? transport;

  /// Optional injected file picker callback (dùng cho kiểm thử chế độ nạp file cục bộ).
  final Future<File?> Function()? filePickerOverride;

  /// Optional factory tạo [OtaUploader] (dùng để cấu hình delay = 0 trong kiểm thử).
  final OtaUploader Function(OtaBleTransport transport, OtaService service)?
      uploaderFactory;

  const OtaScreen({
    super.key,
    this.otaService,
    this.transport,
    this.filePickerOverride,
    this.uploaderFactory,
  });

  @override
  ConsumerState<OtaScreen> createState() => _OtaScreenState();
}

class _OtaScreenState extends ConsumerState<OtaScreen> {
  static const int _minFreeHeapBytes = 10000;
  static const int _minRecommendedSocPct = 20;

  late final OtaService _otaService;
  OtaBleTransport? _cachedControllerTransport;

  _OtaMode _mode = _OtaMode.cloud;
  _OtaChannel _channel = _OtaChannel.prod;

  // Trạng thái ECU (đọc từ 73d50009 và 2c73e84e)
  bool _isRefreshingEcu = false;
  Map<int, String> _installedHashes = const {};
  BikeMemoryInfo? _memoryInfo;
  OtaPreflightCheck? _preflightCheck;

  // Trạng thái Cloud OTA
  bool _isCheckingCloud = false;
  FirmwareRelease? _release;
  String? _cloudError;
  OtaBoardTarget? _downloadingBoard;
  double? _downloadingProgress;
  final Map<OtaBoardTarget, File> _downloadedBoardFiles = <OtaBoardTarget, File>{};

  // Trạng thái Local OTA
  File? _selectedFile;
  int? _selectedFileSizeBytes;
  OtaBoardTarget? _selectedLocalTarget;
  OtaBoardTarget? _autoDetectedTarget;
  bool _showAllLocalBoards = false;

  // Trạng thái nạp OTA & Nhật ký trực tiếp
  bool _isUploading = false;
  OtaUploadProgress? _uploadProgress;
  bool _flashedRebootingBoard = false;
  final List<String> _uploadLogs = <String>[];
  final ScrollController _logScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _otaService = widget.otaService ?? OtaService();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final transport = _resolveTransport();
      final supported = OtaBoardTarget.supportedForModel(transport.bikeModel);
      if (supported.isNotEmpty) {
        setState(() {
          _selectedLocalTarget ??= supported.first;
        });
      }
      if (transport.isConnected && transport.isAuthenticated) {
        unawaited(_refreshEcuStatus(silent: true));
      }
    });
  }

  @override
  void dispose() {
    _logScrollController.dispose();
    super.dispose();
  }

  OtaBleTransport _resolveTransport() {
    if (widget.transport != null) return widget.transport!;
    return _cachedControllerTransport ??=
        ref.read(bleProvider.notifier).createOtaTransport();
  }

  OtaUploader _createUploader() {
    final transport = _resolveTransport();
    if (widget.uploaderFactory != null) {
      return widget.uploaderFactory!(transport, _otaService);
    }
    return OtaUploader(transport: transport, otaService: _otaService);
  }

  /// Snapshot trạng thái xe hiện tại (đọc reactive từ `bleProvider` nếu không inject transport).
  _VehicleSnapshot _readSnapshot() {
    if (widget.transport != null) {
      final t = widget.transport!;
      return _VehicleSnapshot(
        bikeModel: t.bikeModel,
        firmwareVersion: t.firmwareVersion,
        isConnected: t.isConnected,
        isAuthenticated: t.isAuthenticated,
        speedKmh: t.currentSpeedKmh,
        batterySocPct: t.batterySocPct,
        isCharging: t.isCharging,
        boardManifestRaw: null,
      );
    }

    final ble = ref.watch(
      bleProvider.select(
        (s) => (
          bikeModel: s.bikeModel,
          firmwareVersion: s.firmwareVersion ?? s.lastTelemetry?.version,
          isConnected: s.phase == BlePhase.connected,
          isAuthenticated: s.isAuthorized,
          speedKmh: s.lastTelemetry?.speed ?? 0.0,
          batterySocPct: s.lastTelemetry?.percent,
          chargingMsg: s.lastTelemetry?.charging,
          phaseCurrent: s.lastTelemetry?.phase ?? 0.0,
          batteryCurrent: s.lastBattery?.current ?? 0.0,
          boardManifestRaw: s.boardManifest,
        ),
      ),
    );
    return _VehicleSnapshot(
      bikeModel: ble.bikeModel,
      firmwareVersion: ble.firmwareVersion,
      isConnected: ble.isConnected,
      isAuthenticated: ble.isAuthenticated,
      speedKmh: ble.speedKmh,
      batterySocPct: ble.batterySocPct,
      isCharging: ref.read(bleProvider.notifier).isBikeCharging,
      boardManifestRaw: ble.boardManifestRaw,
    );
  }

  Map<int, String> _effectiveInstalledHashes(_VehicleSnapshot snap) {
    if (_installedHashes.isNotEmpty) return _installedHashes;
    final raw = snap.boardManifestRaw;
    if (raw == null || raw.trim().isEmpty) return const {};
    final parts = raw.trim().split('-');
    final parsed = <int, String>{};
    for (var i = 0; i < parts.length && i < 4; i++) {
      final token = parts[i].trim();
      if (token.isEmpty || token == '#') {
        parsed[i] = '';
      } else {
        parsed[i] =
            token.length > 7 ? token.substring(0, 7).toLowerCase() : token.toLowerCase();
      }
    }
    return parsed;
  }

  List<String> _computeLiveBlockers(_VehicleSnapshot snap) {
    final blockers = <String>[];
    if (!snap.isConnected) {
      blockers.add('Xe chưa kết nối Bluetooth.');
    } else if (!snap.isAuthenticated) {
      blockers.add('Phiên BLE chưa được xác thực an toàn.');
    }
    if (snap.speedKmh.abs() >= 0.5) {
      blockers.add(
        'Xe đang di chuyển (${snap.speedKmh.toStringAsFixed(1)} km/h) — cần dừng hẳn 0 km/h.',
      );
    }
    if (snap.isCharging) {
      blockers.add('Xe đang cắm sạc — hãy rút sạc trước khi nâng cấp firmware.');
    }
    final mem = _memoryInfo ?? _preflightCheck?.memoryInfo;
    if (mem != null && mem.freeBytes < _minFreeHeapBytes) {
      blockers.add(
        'RAM trống ECU quá thấp (${(mem.freeBytes / 1024).toStringAsFixed(1)} KB < 10 KB). Hãy tắt/bật lại nguồn xe.',
      );
    }
    return blockers;
  }

  List<String> _computeLiveWarnings(_VehicleSnapshot snap) {
    final warnings = <String>[];
    if (snap.batterySocPct != null && snap.batterySocPct! < _minRecommendedSocPct) {
      warnings.add(
        'Pin xe hiện tại ${snap.batterySocPct}% (khuyến nghị ≥ $_minRecommendedSocPct% để tránh sập nguồn khi nạp).',
      );
    }
    final mem = _memoryInfo ?? _preflightCheck?.memoryInfo;
    if (_preflightCheck != null &&
        mem == null &&
        snap.isConnected &&
        snap.isAuthenticated) {
      warnings.add('Không đọc được thông số bộ nhớ RAM (2c73e84e) từ ECU.');
    }
    return warnings;
  }

  Future<void> _refreshEcuStatus({bool silent = false}) async {
    if (_isRefreshingEcu || _isUploading) return;
    setState(() => _isRefreshingEcu = true);
    try {
      final uploader = _createUploader();
      final hashes = await uploader.readInstalledBoardHashes();
      final preflight = await uploader.runPreflightChecks(checkHeap: true);
      if (!mounted) return;
      setState(() {
        _installedHashes = hashes;
        _preflightCheck = preflight;
        _memoryInfo = preflight.memoryInfo ?? _memoryInfo;
      });
      if (!silent) {
        _showSnack('Đã làm mới hash bo mạch & bộ nhớ RAM ECU.');
      }
    } catch (e) {
      if (!mounted) return;
      if (!silent) {
        _showSnack('Không thể đọc trạng thái ECU: $e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _isRefreshingEcu = false);
    }
  }

  Future<void> _checkCloudUpdates() async {
    if (_isCheckingCloud || _isUploading) return;
    setState(() {
      _isCheckingCloud = true;
      _cloudError = null;
    });
    try {
      final release = await _otaService.fetchLatest(
        beta: _channel == _OtaChannel.beta,
        dev: _channel == _OtaChannel.dev,
      );
      if (!mounted) return;
      setState(() => _release = release);
      final sourceLabel = release.source == FirmwareCatalogSource.officialS3Catalog
          ? ' (từ S3 Dat Bike)'
          : '';
      _showSnack('Đã tải thông tin bản phát hành v${release.version}$sourceLabel.');
    } catch (e) {
      if (!mounted) return;
      setState(() => _cloudError = 'Không thể kiểm tra bản mới từ vms.dat.bike: $e');
    } finally {
      if (mounted) setState(() => _isCheckingCloud = false);
    }
  }

  Future<void> _downloadCloudBoardOnly(
    OtaBoardTarget target,
    BoardFirmware remoteFw,
  ) async {
    if (_isUploading || _downloadingBoard != null) return;
    setState(() {
      _downloadingBoard = target;
      _downloadingProgress = 0.0;
    });
    try {
      final file = await _otaService.downloadBoard(
        remoteFw,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _downloadingProgress =
                total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          });
        },
      );
      if (!mounted) return;
      final sizeBytes = file.existsSync() ? file.lengthSync() : 0;
      setState(() {
        _downloadedBoardFiles[target] = file;
        // Sẵn sàng chuyển sang tab File cục bộ nếu người dùng muốn nạp ngay sau khi tải
        _selectedFile = file;
        _selectedFileSizeBytes = sizeBytes;
        _selectedLocalTarget = target;
        _autoDetectedTarget = target;
      });
      _showSnack(
        'Đã tải & xác minh ${target.displayName} (${_formatBytes(sizeBytes)}): ${_basename(file.path)}',
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('Tải ${target.displayName} thất bại: $e', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _downloadingBoard = null;
          _downloadingProgress = null;
        });
      }
    }
  }

  Future<void> _pickLocalFile() async {
    if (_isUploading) return;
    File? picked;
    try {
      if (widget.filePickerOverride != null) {
        picked = await widget.filePickerOverride!();
      } else {
        PlatformFile? platformFile;
        try {
          platformFile = await FilePicker.pickFile(
            type: FileType.custom,
            allowedExtensions: const ['bin', 'zip'],
          );
        } on PlatformException {
          platformFile = await FilePicker.pickFile(type: FileType.any);
        }
        final path = platformFile?.path;
        if (path != null && path.isNotEmpty) {
          picked = File(path);
        }
      }
    } catch (e) {
      if (mounted) {
        _showSnack('Lỗi chọn file firmware: $e', isError: true);
      }
      return;
    }

    if (picked == null || !mounted) return;
    final fileName = _basename(picked.path);
    int? sizeBytes;
    try {
      if (picked.existsSync()) {
        sizeBytes = picked.lengthSync();
      }
    } catch (_) {}

    final model = _resolveTransport().bikeModel;
    final detected = OtaBoardTarget.detectFromFilename(fileName, model: model);
    final supported = OtaBoardTarget.supportedForModel(model);

    setState(() {
      _selectedFile = picked;
      _selectedFileSizeBytes = sizeBytes;
      _autoDetectedTarget = detected;
      if (detected != null) {
        _selectedLocalTarget = detected;
        if (!supported.contains(detected)) {
          _showAllLocalBoards = true;
        }
      } else {
        _selectedLocalTarget ??=
            supported.isNotEmpty ? supported.first : OtaBoardTarget.vcu;
      }
    });
  }

  bool _isBoardUpToDate(
    OtaBoardTarget target,
    BoardFirmware? remoteFw,
    Map<int, String> installedHashes,
  ) {
    if (remoteFw == null) return true;
    final installed = (installedHashes[target.manifestSlot] ?? '').trim().toLowerCase();
    if (installed.isEmpty) return false;
    final remoteFull = (remoteFw.hash ?? '').trim().toLowerCase();
    final remote7 = remoteFw.shortHash7.trim().toLowerCase();
    if (remoteFull.isNotEmpty && remoteFull.startsWith(installed)) return true;
    if (remote7.isNotEmpty && remote7 == installed) return true;
    return false;
  }

  Future<bool> _confirmFlashDialog({
    required String title,
    required List<OtaBoardTarget> orderedTargets,
    String? extraDetail,
  }) async {
    final willReboot = orderedTargets.any((t) => t.rebootsImmediately);
    final boardSequenceText = orderedTargets
        .asMap()
        .entries
        .map((e) => '${e.key + 1}. ${e.value.displayName}')
        .join('\n');

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            const Icon(Icons.system_update_alt_rounded, color: AppColors.primary, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: AppTypography.headlineSm(color: AppColors.textPrimary)
                    .copyWith(fontWeight: FontWeight.w700, fontSize: 17),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (extraDetail != null) ...[
                Text(
                  extraDetail,
                  style: AppTypography.bodySm(color: AppColors.textPrimary)
                      .copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                'Thứ tự nạp bo mạch qua BLE:',
                style: AppTypography.labelMd(color: AppColors.textDim),
              ),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.panelSecondary,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.panelBorderBright),
                ),
                child: Text(
                  boardSequenceText,
                  style: GoogleFonts.spaceGrotesk(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Lưu ý an toàn bắt buộc:',
                style: AppTypography.labelMd(color: AppColors.red),
              ),
              const SizedBox(height: 6),
              _dialogBullet('Không tắt ứng dụng, không khóa màn hình và giữ điện thoại gần xe.'),
              _dialogBullet('Không cắm sạc, giữ xe đứng yên hoàn toàn (0 km/h) trong suốt quá trình nạp.'),
              if (willReboot)
                _dialogBullet(
                  'Xe sẽ tự khởi động lại sau khi nạp VCU/MainPCB. Nếu kết nối lại lỗi, hãy vào Cài đặt Bluetooth điện thoại > Quên thiết bị rồi ghép đôi lại.',
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(
              'HỦY',
              style: AppTypography.labelLg(color: AppColors.textDim),
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              minimumSize: const Size(120, 42),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              'BẮT ĐẦU NẠP',
              style: AppTypography.labelLg(
                color: AppColors.onPrimary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Widget _dialogBullet(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 5),
            child: Icon(Icons.circle, size: 5, color: AppColors.textDim),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: AppTypography.bodySm(color: AppColors.textDim).copyWith(height: 1.35),
            ),
          ),
        ],
      ),
    );
  }

  void _appendLog(String line) {
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    final entry = '[$ts] $line';
    if (_uploadLogs.isNotEmpty && _uploadLogs.last.endsWith(' $line')) {
      return;
    }
    _uploadLogs.add(entry);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logScrollController.hasClients) {
        _logScrollController.jumpTo(_logScrollController.position.maxScrollExtent);
      }
    });
  }

  void _handleProgress(OtaUploadProgress p) {
    if (!mounted) return;
    setState(() {
      _uploadProgress = p;
      if (p.message.trim().isNotEmpty) {
        final boardPrefix = p.currentBoard != null ? '[${p.currentBoard!.displayName}] ' : '';
        _appendLog('$boardPrefix${p.message}');
      }
      if (p.error != null && p.error!.trim().isNotEmpty) {
        _appendLog('LỖI: ${p.error}');
      }
    });
  }

  Future<void> _startCloudFlash(List<OtaBoardTarget> targets) async {
    final release = _release;
    if (release == null || targets.isEmpty || _isUploading) return;
    final ordered = OtaBoardTarget.orderedFlashSequence(targets);

    final ok = await _confirmFlashDialog(
      title: 'Xác nhận cập nhật Firmware',
      orderedTargets: ordered,
      extraDetail: 'Phiên bản đích: v${release.version} (${_channelLabel(_channel)})',
    );
    if (!ok || !mounted) return;

    setState(() {
      _isUploading = true;
      _flashedRebootingBoard = ordered.any((t) => t.rebootsImmediately);
      _uploadLogs.clear();
      _uploadProgress = OtaUploadProgress(
        stage: OtaStage.checkingSafety,
        currentBoard: ordered.first,
        boardIndex: 1,
        totalBoards: ordered.length,
        progress: 0.0,
        bytesSent: 0,
        totalBytes: 0,
        bytesPerSecond: 0.0,
        message: 'Bắt đầu kiểm tra an toàn trước khi nạp...',
      );
      _appendLog('Khởi chạy cập nhật Cloud v${release.version} (${ordered.length} bo mạch).');
    });

    try {
      final uploader = _createUploader();
      await uploader.uploadRelease(
        release: release,
        targets: ordered,
        onProgress: _handleProgress,
      );
      if (!mounted) return;
      setState(() {
        _uploadProgress = OtaUploadProgress(
          stage: OtaStage.completed,
          currentBoard: ordered.last,
          boardIndex: ordered.length,
          totalBoards: ordered.length,
          progress: 1.0,
          bytesSent: _uploadProgress?.totalBytes ?? 0,
          totalBytes: _uploadProgress?.totalBytes ?? 0,
          bytesPerSecond: _uploadProgress?.bytesPerSecond ?? 0,
          message: 'Đã nạp xong ${ordered.length} bo mạch!',
        );
        _appendLog('Hoàn tất cập nhật toàn bộ bo mạch.');
      });
      _showSnack('Cập nhật firmware hoàn tất!');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploadProgress = OtaUploadProgress(
          stage: OtaStage.failed,
          currentBoard: _uploadProgress?.currentBoard ?? ordered.first,
          boardIndex: _uploadProgress?.boardIndex ?? 1,
          totalBoards: ordered.length,
          progress: _uploadProgress?.progress ?? 0.0,
          bytesSent: _uploadProgress?.bytesSent ?? 0,
          totalBytes: _uploadProgress?.totalBytes ?? 0,
          bytesPerSecond: 0,
          message: 'Nạp firmware thất bại.',
          error: '$e',
        );
        _appendLog('THẤT BẠI: $e');
      });
      _showSnack('Nạp firmware thất bại: $e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _isUploading = false);
      }
    }
  }

  Future<void> _startLocalFlash(OtaBoardTarget target) async {
    final file = _selectedFile;
    if (file == null || _isUploading) return;

    final fileName = _basename(file.path);
    final sizeText = _formatBytes(_selectedFileSizeBytes ?? 0);

    final ok = await _confirmFlashDialog(
      title: 'Xác nhận nạp file cục bộ',
      orderedTargets: [target],
      extraDetail: 'File: $fileName ($sizeText) → ${target.displayName}',
    );
    if (!ok || !mounted) return;

    setState(() {
      _isUploading = true;
      _flashedRebootingBoard = target.rebootsImmediately;
      _uploadLogs.clear();
      _uploadProgress = OtaUploadProgress(
        stage: OtaStage.checkingSafety,
        currentBoard: target,
        boardIndex: 1,
        totalBoards: 1,
        progress: 0.0,
        bytesSent: 0,
        totalBytes: _selectedFileSizeBytes ?? 0,
        bytesPerSecond: 0.0,
        message: 'Đang kiểm tra an toàn & chuẩn bị nạp $fileName...',
      );
      _appendLog('Khởi chạy nạp file cục bộ $fileName vào ${target.displayName}.');
    });

    try {
      final uploader = _createUploader();
      await uploader.uploadLocalFile(
        file: file,
        target: target,
        onProgress: _handleProgress,
      );
      if (!mounted) return;
      setState(() {
        _uploadProgress = OtaUploadProgress(
          stage: OtaStage.completed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          progress: 1.0,
          bytesSent: _uploadProgress?.totalBytes ?? 0,
          totalBytes: _uploadProgress?.totalBytes ?? 0,
          bytesPerSecond: _uploadProgress?.bytesPerSecond ?? 0,
          message: 'Đã nạp thành công $fileName cho ${target.displayName}!',
        );
        _appendLog('Hoàn tất nạp file cục bộ.');
      });
      _showSnack('Nạp file firmware cục bộ thành công!');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploadProgress = OtaUploadProgress(
          stage: OtaStage.failed,
          currentBoard: target,
          boardIndex: 1,
          totalBoards: 1,
          progress: _uploadProgress?.progress ?? 0.0,
          bytesSent: _uploadProgress?.bytesSent ?? 0,
          totalBytes: _uploadProgress?.totalBytes ?? 0,
          bytesPerSecond: 0,
          message: 'Nạp file cục bộ thất bại.',
          error: '$e',
        );
        _appendLog('THẤT BẠI: $e');
      });
      _showSnack('Nạp file thất bại: $e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _isUploading = false);
      }
    }
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: AppTypography.bodySm(color: Colors.white),
          ),
          backgroundColor: isError ? AppColors.red : AppColors.onSurface,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
        ),
      );
  }

  /// Trả về bộ màu thích ứng Dark/Light nhưng giữ nguyên bảng màu Kinetic Stitch EV ở Light mode.
  _OtaPalette _palette(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    if (!isDark) {
      return const _OtaPalette(
        bg: AppColors.bg,
        panel: AppColors.panel,
        panelSecondary: AppColors.panelSecondary,
        border: AppColors.panelBorder,
        borderBright: AppColors.panelBorderBright,
        textPrimary: AppColors.textPrimary,
        textDim: AppColors.textDim,
        textMuted: AppColors.textMuted,
      );
    }
    final cs = theme.colorScheme;
    return _OtaPalette(
      bg: theme.scaffoldBackgroundColor,
      panel: cs.surfaceContainerLow,
      panelSecondary: cs.surfaceContainer,
      border: cs.outlineVariant.withValues(alpha: 0.4),
      borderBright: cs.outlineVariant,
      textPrimary: cs.onSurface,
      textDim: cs.onSurfaceVariant,
      textMuted: cs.onSurfaceVariant.withValues(alpha: 0.7),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pal = _palette(context);

    final snap = _readSnapshot();
    final installedHashes = _effectiveInstalledHashes(snap);
    final blockers = _computeLiveBlockers(snap);
    final warnings = _computeLiveWarnings(snap);
    final canFlash = blockers.isEmpty && !_isUploading;
    final supportedTargets = OtaBoardTarget.supportedForModel(snap.bikeModel);

    return PopScope(
      canPop: !_isUploading,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isUploading) {
          _showSnack(
            'Đang nạp firmware qua BLE — vui lòng không thoát màn hình!',
            isError: true,
          );
        }
      },
      child: Scaffold(
        backgroundColor: pal.bg,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          centerTitle: true,
          leading: IconButton(
            icon: Icon(
              Icons.arrow_back_ios_new_rounded,
              size: 20,
              color: _isUploading ? pal.textMuted : pal.textPrimary,
            ),
            onPressed: () {
              if (_isUploading) {
                _showSnack(
                  'Đang nạp firmware qua BLE — vui lòng đợi hoàn tất!',
                  isError: true,
                );
                return;
              }
              if (Navigator.of(context).canPop()) {
                Navigator.of(context).pop();
              }
            },
          ),
          title: Text(
            'Cập nhật Firmware (OTA)',
            style: GoogleFonts.plusJakartaSans(
              fontWeight: FontWeight.w700,
              fontSize: 17.5,
              color: pal.textPrimary,
            ),
          ),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 36),
          children: [
            // 1. Header / Trạng thái xe & Kiểm tra an toàn
            _buildVehicleStatusCard(pal, snap, blockers, warnings),
            const SizedBox(height: 16),

            // 2. Live Progress & Log Panel (hiện khi đang nạp hoặc có kết quả nạp)
            if (_isUploading || _uploadProgress != null || _uploadLogs.isNotEmpty) ...[
              _buildUploadProgressPanel(pal),
              const SizedBox(height: 16),
            ],

            // 3. Bộ chọn chế độ: Cloud Chính Hãng vs File Cục Bộ
            _buildModeSwitcher(pal),
            const SizedBox(height: 16),

            // 4. Nội dung chế độ đang chọn
            if (_mode == _OtaMode.cloud)
              _buildCloudSection(
                pal: pal,
                snap: snap,
                supportedTargets: supportedTargets,
                installedHashes: installedHashes,
                canFlash: canFlash,
              )
            else
              _buildLocalSection(
                pal: pal,
                snap: snap,
                supportedTargets: supportedTargets,
                canFlash: canFlash,
              ),
          ],
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 1. HEADER / CURRENT VEHICLE STATUS & SAFETY PREFLIGHT CARD
  // ═══════════════════════════════════════════════════════════════════════════
  Widget _buildVehicleStatusCard(
    _OtaPalette pal,
    _VehicleSnapshot snap,
    List<String> blockers,
    List<String> warnings,
  ) {
    final mem = _memoryInfo ?? _preflightCheck?.memoryInfo;
    final statusLabel = !snap.isConnected
        ? 'Chưa kết nối'
        : (snap.isAuthenticated ? 'Đã xác thực' : 'Chưa xác thực');
    final statusColor = !snap.isConnected
        ? pal.textDim
        : (snap.isAuthenticated ? AppColors.tertiary : AppColors.amber);

    final speedOk = snap.speedKmh.abs() < 0.5;
    final chargerOk = !snap.isCharging;
    final socOk = snap.batterySocPct == null || snap.batterySocPct! >= _minRecommendedSocPct;
    final heapOk = mem == null || mem.freeBytes >= _minFreeHeapBytes;

    return Panel(
      padding: const EdgeInsets.all(16),
      borderRadius: 20,
      color: pal.panel,
      borderColor: pal.border,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const TemplateBadgeIcon(
                icon: Icons.system_update_rounded,
                color: AppColors.primary,
                size: 44,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      snap.bikeModel.displayName,
                      style: GoogleFonts.spaceGrotesk(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                        color: pal.textPrimary,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Firmware: ${(snap.firmwareVersion != null && snap.firmwareVersion!.trim().isNotEmpty) ? snap.firmwareVersion!.trim() : "Chưa đồng bộ"}',
                      style: AppTypography.bodySm(color: pal.textDim),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              StatusPill(
                label: statusLabel,
                color: statusColor,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(color: pal.border, height: 1),
          const SizedBox(height: 12),

          // Hàng tiêu đề an toàn + nút làm mới hash & RAM ECU
          Row(
            children: [
              Expanded(
                child: Text(
                  'ĐIỀU KIỆN AN TOÀN TRƯỚC KHI NẠP',
                  style: AppTypography.labelSm(
                    color: pal.textDim,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: (snap.isConnected && !_isRefreshingEcu && !_isUploading)
                    ? () => _refreshEcuStatus()
                    : null,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: snap.isConnected
                        ? AppColors.primary.withValues(alpha: 0.10)
                        : pal.panelSecondary,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: snap.isConnected
                          ? AppColors.primary.withValues(alpha: 0.28)
                          : pal.borderBright,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_isRefreshingEcu)
                        const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: AppColors.primary,
                          ),
                        )
                      else
                        Icon(
                          Icons.refresh_rounded,
                          size: 14,
                          color: snap.isConnected ? AppColors.primary : pal.textMuted,
                        ),
                      const SizedBox(width: 4),
                      Text(
                        _isRefreshingEcu ? 'Đang đọc...' : 'Làm mới ECU',
                        style: AppTypography.labelSm(
                          color: snap.isConnected ? AppColors.primary : pal.textMuted,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // 4 Safety Preflight Pills (Wrap để không bao giờ overflow trên màn nhỏ)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _safetyPill(
                icon: speedOk ? Icons.check_circle_rounded : Icons.speed_rounded,
                label: speedOk
                    ? 'Xe dừng (0 km/h)'
                    : 'Đang chạy (${snap.speedKmh.toStringAsFixed(0)} km/h)',
                color: speedOk ? AppColors.tertiary : AppColors.red,
              ),
              _safetyPill(
                icon: chargerOk ? Icons.power_off_rounded : Icons.electrical_services_rounded,
                label: chargerOk ? 'Đã rút sạc' : 'Đang cắm sạc',
                color: chargerOk ? AppColors.tertiary : AppColors.red,
              ),
              _safetyPill(
                icon: Icons.battery_std_rounded,
                label: snap.batterySocPct == null
                    ? 'Pin: --%'
                    : (socOk
                        ? 'Pin ${snap.batterySocPct}% (≥ 20%)'
                        : 'Pin ${snap.batterySocPct}% (< 20%)'),
                color: snap.batterySocPct == null
                    ? pal.textDim
                    : (socOk ? AppColors.tertiary : AppColors.amber),
              ),
              _safetyPill(
                icon: Icons.memory_rounded,
                label: mem == null
                    ? 'RAM ECU: --'
                    : (heapOk
                        ? 'RAM ECU ${(mem.freeBytes / 1024).toStringAsFixed(1)} KB'
                        : 'RAM thấp ${(mem.freeBytes / 1024).toStringAsFixed(1)} KB'),
                color: mem == null
                    ? pal.textDim
                    : (heapOk ? AppColors.tertiary : AppColors.red),
              ),
            ],
          ),

          if (blockers.isNotEmpty) ...[
            const SizedBox(height: 12),
            NoticeBanner(
              color: AppColors.red,
              text: blockers.join('\n'),
            ),
          ],
          if (warnings.isNotEmpty) ...[
            const SizedBox(height: 10),
            NoticeBanner(
              color: AppColors.amber,
              text: warnings.join('\n'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _safetyPill({
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(9999),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13.5, color: color),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              style: AppTypography.labelSm(color: color, fontWeight: FontWeight.w700)
                  .copyWith(letterSpacing: 0.1),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 2. MODE SWITCHER (CLOUD vs LOCAL)
  // ═══════════════════════════════════════════════════════════════════════════
  Widget _buildModeSwitcher(_OtaPalette pal) {
    return Panel(
      padding: const EdgeInsets.all(6),
      borderRadius: 16,
      color: pal.panel,
      borderColor: pal.border,
      child: Row(
        children: [
          Expanded(
            child: _modeTabButton(
              pal: pal,
              selected: _mode == _OtaMode.cloud,
              icon: Icons.cloud_download_rounded,
              label: 'Chính hãng (Cloud)',
              onTap: _isUploading ? null : () => setState(() => _mode = _OtaMode.cloud),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _modeTabButton(
              pal: pal,
              selected: _mode == _OtaMode.local,
              icon: Icons.folder_open_rounded,
              label: 'File cục bộ (.bin/.zip)',
              onTap: _isUploading ? null : () => setState(() => _mode = _OtaMode.local),
            ),
          ),
        ],
      ),
    );
  }

  Widget _modeTabButton({
    required _OtaPalette pal,
    required bool selected,
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
  }) {
    return Material(
      color: selected ? AppColors.primary : Colors.transparent,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? AppColors.onPrimary : pal.textDim,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  style: AppTypography.labelMd(
                    color: selected ? AppColors.onPrimary : pal.textDim,
                    fontWeight: FontWeight.w700,
                  ).copyWith(letterSpacing: 0.1),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 3. MODE 1 — CLOUD FIRMWARE (vms.dat.bike)
  // ═══════════════════════════════════════════════════════════════════════════
  Widget _buildCloudSection({
    required _OtaPalette pal,
    required _VehicleSnapshot snap,
    required List<OtaBoardTarget> supportedTargets,
    required Map<int, String> installedHashes,
    required bool canFlash,
  }) {
    final release = _release;
    final availableTargets = release == null
        ? const <OtaBoardTarget>[]
        : supportedTargets
            .where((t) => release.firmwares.containsKey(t.apiKey))
            .toList();
    final outdatedTargets = release == null
        ? const <OtaBoardTarget>[]
        : availableTargets
            .where((t) => !_isBoardUpToDate(t, release.firmwares[t.apiKey], installedHashes))
            .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle('CẬP NHẬT FIRMWARE CHÍNH HÃNG (VMS.DAT.BIKE)'),
        const SizedBox(height: 10),

        // Thẻ chọn kênh & nút kiểm tra bản mới
        Panel(
          padding: const EdgeInsets.all(16),
          borderRadius: 20,
          color: pal.panel,
          borderColor: pal.border,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Kênh phát hành',
                style: AppTypography.labelMd(color: pal.textDim),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _OtaChannel.values.map((ch) {
                  final active = _channel == ch;
                  return ChoiceChip(
                    label: Text(_channelLabel(ch)),
                    selected: active,
                    onSelected: _isUploading
                        ? null
                        : (_) => setState(() {
                              _channel = ch;
                              _cloudError = null;
                            }),
                    selectedColor: AppColors.primary.withValues(alpha: 0.14),
                    backgroundColor: pal.panelSecondary,
                    labelStyle: AppTypography.labelMd(
                      color: active ? AppColors.primary : pal.textDim,
                      fontWeight: FontWeight.w700,
                    ),
                    side: BorderSide(
                      color: active ? AppColors.primary : pal.borderBright,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: (_isCheckingCloud || _isUploading) ? null : _checkCloudUpdates,
                  icon: _isCheckingCloud
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.manage_search_rounded, size: 19),
                  label: Text(
                    _isCheckingCloud ? 'Đang kiểm tra máy chủ...' : 'Kiểm tra bản mới',
                  ),
                ),
              ),
              if (_cloudError != null) ...[
                const SizedBox(height: 12),
                NoticeBanner(color: AppColors.red, text: _cloudError!),
              ],
            ],
          ),
        ),

        if (release != null) ...[
          const SizedBox(height: 16),

          // Thẻ thông tin bản phát hành & release notes
          Panel(
            padding: const EdgeInsets.all(16),
            borderRadius: 20,
            color: pal.panel,
            borderColor: pal.border,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Phiên bản v${release.version}',
                        style: GoogleFonts.spaceGrotesk(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          color: pal.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    StatusPill(
                      label: release.isDev
                          ? 'DEV'
                          : (release.isBeta ? 'BETA' : 'PROD'),
                      color: release.isDev
                          ? AppColors.amber
                          : (release.isBeta ? AppColors.secondary : AppColors.primary),
                    ),
                  ],
                ),
                if (release.sourceNotice != null &&
                    release.sourceNotice!.trim().isNotEmpty) ...[
                  const SizedBox(height: 10),
                  NoticeBanner(
                    color: AppColors.primary,
                    text: release.sourceNotice!.trim(),
                  ),
                ],
                if (release.displayReleaseNote.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: pal.panelSecondary,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: pal.border),
                    ),
                    child: Text(
                      release.displayReleaseNote,
                      style: AppTypography.bodySm(color: pal.textDim)
                          .copyWith(height: 1.45),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Text(
                  'Bo mạch hỗ trợ cho ${snap.bikeModel.displayName} (${supportedTargets.length} bo mạch)',
                  style: AppTypography.labelMd(color: pal.textDim),
                ),
                const SizedBox(height: 10),

                // Danh sách bo mạch lọc đúng theo BikeModel
                for (var i = 0; i < supportedTargets.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  _buildCloudBoardTile(
                    pal: pal,
                    target: supportedTargets[i],
                    remoteFw: release.firmwares[supportedTargets[i].apiKey],
                    installedHash:
                        installedHashes[supportedTargets[i].manifestSlot] ?? '',
                    canFlash: canFlash,
                  ),
                ],

                const SizedBox(height: 16),
                _buildPrimaryActionButton(
                  icon: Icons.bolt_rounded,
                  title: outdatedTargets.isEmpty
                      ? 'Tất cả bo mạch đã mới nhất'
                      : 'Tải & Nạp Firmware qua BLE',
                  subtitle: outdatedTargets.isEmpty
                      ? 'Có thể chọn nạp lại từng bo mạch ở danh sách trên'
                      : 'Nạp ${outdatedTargets.length} bo mạch theo đúng thứ tự Dat Bike',
                  backgroundColor: outdatedTargets.isEmpty
                      ? AppColors.tertiary
                      : AppColors.primary,
                  onPressed: (canFlash && outdatedTargets.isNotEmpty)
                      ? () => _startCloudFlash(outdatedTargets)
                      : null,
                ),
              ],
            ),
          ),
        ] else ...[
          const SizedBox(height: 12),
          Panel(
            padding: const EdgeInsets.all(16),
            borderRadius: 18,
            color: pal.panel,
            borderColor: pal.border,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Bo mạch thuộc dòng ${snap.bikeModel.displayName}:',
                  style: AppTypography.labelMd(color: pal.textDim),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: supportedTargets.map((t) {
                    final hash = installedHashes[t.manifestSlot] ?? '';
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: pal.panelSecondary,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: pal.borderBright),
                      ),
                      child: Text(
                        hash.isNotEmpty ? '${t.displayName} ($hash)' : t.displayName,
                        style: GoogleFonts.spaceGrotesk(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: pal.textPrimary,
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCloudBoardTile({
    required _OtaPalette pal,
    required OtaBoardTarget target,
    required BoardFirmware? remoteFw,
    required String installedHash,
    required bool canFlash,
  }) {
    final upToDate = _isBoardUpToDate(target, remoteFw, {
      target.manifestSlot: installedHash,
    });
    final hasRemote = remoteFw != null;
    final badgeLabel = !hasRemote
        ? 'Không có gói'
        : (upToDate ? 'Đã mới nhất' : 'Cần cập nhật');
    final badgeColor = !hasRemote
        ? pal.textMuted
        : (upToDate ? AppColors.tertiary : AppColors.amber);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panelSecondary,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: (!upToDate && hasRemote)
              ? AppColors.amber.withValues(alpha: 0.45)
              : pal.border,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                target.isHeatshrinkZip ? Icons.archive_outlined : Icons.memory_rounded,
                size: 18,
                color: AppColors.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  target.displayName,
                  style: GoogleFonts.spaceGrotesk(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: pal.textPrimary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(9999),
                  border: Border.all(color: badgeColor.withValues(alpha: 0.32)),
                ),
                child: Text(
                  badgeLabel,
                  style: AppTypography.labelSm(
                    color: badgeColor,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Đang cài: ${installedHash.isNotEmpty ? installedHash : "Chưa rõ"}',
                style: GoogleFonts.spaceGrotesk(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: pal.textDim,
                ),
              ),
              Text(
                'Bản mới: ${hasRemote && remoteFw.shortHash7.isNotEmpty ? remoteFw.shortHash7 : "—"}',
                style: GoogleFonts.spaceGrotesk(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: pal.textPrimary,
                ),
              ),
              Text(
                target.isHeatshrinkZip ? '.zip (heatshrink)' : '.bin (ESP32)',
                style: AppTypography.labelSm(color: pal.textMuted),
              ),
            ],
          ),
          if (hasRemote) ...[
            const SizedBox(height: 10),
            Builder(
              builder: (context) {
                final isThisDownloading = _downloadingBoard == target;
                final hasCached = _downloadedBoardFiles.containsKey(target);
                final pctLabel = isThisDownloading
                    ? (_downloadingProgress != null
                        ? 'Đang tải ${(_downloadingProgress! * 100).round()}%...'
                        : 'Đang tải...')
                    : (hasCached ? 'Đã tải sẵn' : 'Tải về máy');
                return Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        side: BorderSide(
                          color: hasCached
                              ? AppColors.tertiary.withValues(alpha: 0.45)
                              : pal.borderBright,
                        ),
                      ),
                      onPressed: (_isUploading || _downloadingBoard != null)
                          ? null
                          : () => _downloadCloudBoardOnly(target, remoteFw),
                      icon: isThisDownloading
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.8,
                                color: AppColors.primary,
                              ),
                            )
                          : Icon(
                              hasCached
                                  ? Icons.download_done_rounded
                                  : Icons.download_rounded,
                              size: 15,
                              color: hasCached ? AppColors.tertiary : pal.textPrimary,
                            ),
                      label: Text(
                        pctLabel,
                        style: AppTypography.labelSm(
                          color: hasCached ? AppColors.tertiary : pal.textPrimary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        side: BorderSide(
                          color: canFlash
                              ? AppColors.primary.withValues(alpha: 0.35)
                              : pal.borderBright,
                        ),
                      ),
                      onPressed: canFlash ? () => _startCloudFlash([target]) : null,
                      icon: const Icon(Icons.upload_rounded, size: 15),
                      label: Text(
                        upToDate ? 'Nạp lại bo này' : 'Nạp bo này',
                        style: AppTypography.labelSm(
                          color: canFlash ? AppColors.primary : pal.textMuted,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 4. MODE 2 — LOCAL FILE (.bin / .zip)
  // ═══════════════════════════════════════════════════════════════════════════
  Widget _buildLocalSection({
    required _OtaPalette pal,
    required _VehicleSnapshot snap,
    required List<OtaBoardTarget> supportedTargets,
    required bool canFlash,
  }) {
    final file = _selectedFile;
    final fileName = file != null ? _basename(file.path) : null;
    final lowerName = fileName?.toLowerCase() ?? '';
    final isZip = lowerName.endsWith('.zip');
    final isBin = lowerName.endsWith('.bin');

    final dropdownOptions = _showAllLocalBoards
        ? OtaBoardTarget.values
        : (supportedTargets.isNotEmpty ? supportedTargets : OtaBoardTarget.values);

    final effectiveTarget =
        (_selectedLocalTarget != null && dropdownOptions.contains(_selectedLocalTarget))
            ? _selectedLocalTarget!
            : dropdownOptions.first;

    final extensionMismatch = file != null &&
        ((effectiveTarget.isHeatshrinkZip && isBin) ||
            (!effectiveTarget.isHeatshrinkZip && isZip));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle('NẠP FILE FIRMWARE CỤC BỘ (.BIN / .ZIP)'),
        const SizedBox(height: 10),

        const NoticeBanner(
          color: AppColors.amber,
          text:
              'Cảnh báo an toàn: Chỉ nạp file firmware đúng dòng xe & đúng bo mạch. File .zip của Động cơ (VESC) / PCU là định dạng nén heatshrink và được gửi nguyên bản KHÔNG giải nén.',
        ),
        const SizedBox(height: 12),

        Panel(
          padding: const EdgeInsets.all(16),
          borderRadius: 20,
          color: pal.panel,
          borderColor: pal.border,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _isUploading ? null : _pickLocalFile,
                  icon: const Icon(Icons.attach_file_rounded, size: 19),
                  label: const Text('Chọn file firmware (.bin / .zip)'),
                ),
              ),

              if (file != null && fileName != null) ...[
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: pal.panelSecondary,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: pal.borderBright),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            isZip ? Icons.folder_zip_rounded : Icons.description_rounded,
                            size: 18,
                            color: AppColors.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              fileName,
                              style: GoogleFonts.spaceGrotesk(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: pal.textPrimary,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          _infoChip(
                            'Dung lượng: ${_formatBytes(_selectedFileSizeBytes ?? 0)}',
                            pal.textPrimary,
                          ),
                          _infoChip(
                            isZip
                                ? '.zip heatshrink (gửi nguyên bản, không giải nén)'
                                : (isBin
                                    ? '.bin ESP32 (nén raw-deflate khi truyền BLE)'
                                    : 'Định dạng tùy chỉnh'),
                            isZip ? AppColors.secondary : AppColors.primary,
                          ),
                          if (_autoDetectedTarget != null)
                            _infoChip(
                              'Tự nhận diện: ${_autoDetectedTarget!.displayName}',
                              AppColors.tertiary,
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 16),
              Text(
                'Bo mạch đích cần nạp',
                style: AppTypography.labelMd(color: pal.textDim),
              ),
              const SizedBox(height: 8),
              InputDecorator(
                decoration: InputDecoration(
                  filled: true,
                  fillColor: pal.panelSecondary,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: pal.borderBright),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: pal.borderBright),
                  ),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<OtaBoardTarget>(
                    value: effectiveTarget,
                    isExpanded: true,
                    dropdownColor: pal.panel,
                    items: dropdownOptions.map((target) {
                      final isSupported = supportedTargets.contains(target);
                      return DropdownMenuItem<OtaBoardTarget>(
                        value: target,
                        child: Text(
                          isSupported
                              ? target.displayName
                              : '${target.displayName} (Ngoài model ${snap.bikeModel.code})',
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.bodyMd(color: pal.textPrimary)
                              .copyWith(fontSize: 14, fontWeight: FontWeight.w600),
                        ),
                      );
                    }).toList(),
                    onChanged: _isUploading
                        ? null
                        : (val) {
                            if (val != null) {
                              setState(() => _selectedLocalTarget = val);
                            }
                          },
                  ),
                ),
              ),

              const SizedBox(height: 6),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  'Hiển thị tất cả 6 bo mạch Dat Bike (mặc định lọc theo ${snap.bikeModel.displayName})',
                  style: AppTypography.bodySm(color: pal.textDim),
                ),
                value: _showAllLocalBoards,
                onChanged: _isUploading
                    ? null
                    : (v) {
                        setState(() {
                          _showAllLocalBoards = v ?? false;
                          if (!_showAllLocalBoards &&
                              supportedTargets.isNotEmpty &&
                              !supportedTargets.contains(_selectedLocalTarget)) {
                            _selectedLocalTarget = supportedTargets.first;
                          }
                        });
                      },
              ),

              if (extensionMismatch) ...[
                const SizedBox(height: 8),
                NoticeBanner(
                  color: AppColors.red,
                  text:
                      'Đuôi file không khớp với bo mạch đích: ${effectiveTarget.displayName} thường dùng ${effectiveTarget.isHeatshrinkZip ? ".zip (heatshrink)" : ".bin (ESP32)"}. Hãy kiểm tra lại trước khi nạp!',
                ),
              ],

              const SizedBox(height: 16),
              _buildPrimaryActionButton(
                icon: Icons.upload_file_rounded,
                title: 'Nạp file này qua BLE',
                subtitle: fileName != null
                    ? '$fileName → ${effectiveTarget.displayName}'
                    : 'Chọn file .bin hoặc .zip trước',
                backgroundColor: AppColors.primary,
                onPressed: (canFlash && file != null)
                    ? () => _startLocalFlash(effectiveTarget)
                    : null,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPrimaryActionButton({
    required IconData icon,
    required String title,
    required String subtitle,
    required Color backgroundColor,
    required VoidCallback? onPressed,
  }) {
    return SizedBox(
      width: double.infinity,
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          backgroundColor: backgroundColor,
          foregroundColor: Colors.white,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
        onPressed: onPressed,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 22),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.2,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    subtitle,
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 11,
                      fontWeight: FontWeight.w400,
                      color: Colors.white.withValues(alpha: 0.85),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoChip(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Text(
        text,
        style: AppTypography.labelSm(color: color, fontWeight: FontWeight.w600),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 5. LIVE OTA UPLOAD PROGRESS & LOG PANEL
  // ═══════════════════════════════════════════════════════════════════════════
  Widget _buildUploadProgressPanel(_OtaPalette pal) {
    final p = _uploadProgress;
    final stage = p?.stage ?? OtaStage.idle;
    final pct = ((p?.progress ?? 0.0).clamp(0.0, 1.0) * 100).round();
    final stageColor = stage == OtaStage.failed
        ? AppColors.red
        : (stage == OtaStage.completed ? AppColors.tertiary : AppColors.primary);

    final showRebootHint = _flashedRebootingBoard &&
        (stage == OtaStage.finalizing ||
            stage == OtaStage.completed ||
            stage == OtaStage.verifyingHash);

    return Panel(
      padding: const EdgeInsets.all(16),
      borderRadius: 20,
      color: pal.panel,
      hasActiveHalo: _isUploading,
      borderColor: stage == OtaStage.failed
          ? AppColors.red.withValues(alpha: 0.45)
          : (stage == OtaStage.completed
              ? AppColors.tertiary.withValues(alpha: 0.45)
              : pal.border),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                stage == OtaStage.completed
                    ? Icons.check_circle_rounded
                    : (stage == OtaStage.failed
                        ? Icons.error_rounded
                        : Icons.sync_rounded),
                color: stageColor,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _stageLabel(stage),
                  style: GoogleFonts.spaceGrotesk(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: stageColor,
                  ),
                ),
              ),
              Text(
                '$pct%',
                style: GoogleFonts.spaceGrotesk(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: stageColor,
                ),
              ),
            ],
          ),

          if (p != null && p.currentBoard != null && p.totalBoards > 0) ...[
            const SizedBox(height: 6),
            Text(
              '${p.boardIndex}/${p.totalBoards} — ${p.currentBoard!.displayName}',
              style: AppTypography.labelMd(color: pal.textPrimary),
            ),
          ],

          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(9999),
            child: LinearProgressIndicator(
              value: _isUploading &&
                      (stage == OtaStage.checkingSafety ||
                          stage == OtaStage.startingOta ||
                          stage == OtaStage.verifyingHash) &&
                      (p?.progress ?? 0) <= 0
                  ? null
                  : (p?.progress ?? 0.0).clamp(0.0, 1.0),
              minHeight: 8,
              color: stageColor,
              backgroundColor: pal.panelSecondary,
            ),
          ),

          if (p != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 14,
              runSpacing: 4,
              children: [
                if (p.totalBytes > 0)
                  Text(
                    'Đã truyền: ${_formatBytes(p.bytesSent)} / ${_formatBytes(p.totalBytes)}',
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: pal.textDim,
                    ),
                  ),
                if (p.bytesPerSecond > 0)
                  Text(
                    'Tốc độ: ${(p.bytesPerSecond / 1024).toStringAsFixed(1)} KB/s',
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppColors.primary,
                    ),
                  ),
              ],
            ),
          ],

          if (p?.error != null && p!.error!.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            NoticeBanner(color: AppColors.red, text: p.error!),
          ],

          if (showRebootHint) ...[
            const SizedBox(height: 10),
            const NoticeBanner(
              color: AppColors.primary,
              text:
                  'Xe đang khởi động lại — nếu kết nối lại lỗi, hãy vào Cài đặt Bluetooth điện thoại > Quên thiết bị và ghép đôi lại.',
            ),
          ],

          if (_uploadLogs.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              'NHẬT KÝ TIẾN TRÌNH',
              style: AppTypography.labelSm(
                color: pal.textDim,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              height: 128,
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: pal.panelSecondary,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: pal.border),
              ),
              child: ListView.builder(
                controller: _logScrollController,
                itemCount: _uploadLogs.length,
                itemBuilder: (_, idx) => Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Text(
                    _uploadLogs[idx],
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 11.5,
                      color: pal.textPrimary,
                      height: 1.35,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _channelLabel(_OtaChannel channel) {
    switch (channel) {
      case _OtaChannel.prod:
        return 'Prod';
      case _OtaChannel.beta:
        return 'Beta';
      case _OtaChannel.dev:
        return 'Dev';
    }
  }

  static String _stageLabel(OtaStage stage) {
    switch (stage) {
      case OtaStage.idle:
        return 'Sẵn sàng';
      case OtaStage.checkingSafety:
        return 'Đang kiểm tra an toàn ECU';
      case OtaStage.downloading:
        return 'Đang tải firmware từ máy chủ';
      case OtaStage.startingOta:
        return 'Đang khởi động phiên OTA (START_OTA)';
      case OtaStage.transferring:
        return 'Đang truyền dữ liệu nén qua BLE';
      case OtaStage.finalizing:
        return 'Đang hoàn tất nạp (END_OTA)';
      case OtaStage.verifyingHash:
        return 'Đang xác minh mã hash bo mạch';
      case OtaStage.completed:
        return 'Cập nhật firmware thành công';
      case OtaStage.failed:
        return 'Cập nhật firmware thất bại';
    }
  }

  static String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final idx = normalized.lastIndexOf('/');
    return idx >= 0 ? normalized.substring(idx + 1) : normalized;
  }

  static String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }
}

class _OtaPalette {
  final Color bg;
  final Color panel;
  final Color panelSecondary;
  final Color border;
  final Color borderBright;
  final Color textPrimary;
  final Color textDim;
  final Color textMuted;

  const _OtaPalette({
    required this.bg,
    required this.panel,
    required this.panelSecondary,
    required this.border,
    required this.borderBright,
    required this.textPrimary,
    required this.textDim,
    required this.textMuted,
  });
}

class _VehicleSnapshot {
  final BikeModel bikeModel;
  final String? firmwareVersion;
  final bool isConnected;
  final bool isAuthenticated;
  final double speedKmh;
  final int? batterySocPct;
  final bool isCharging;
  final String? boardManifestRaw;

  const _VehicleSnapshot({
    required this.bikeModel,
    required this.firmwareVersion,
    required this.isConnected,
    required this.isAuthenticated,
    required this.speedKmh,
    required this.batterySocPct,
    required this.isCharging,
    required this.boardManifestRaw,
  });
}
