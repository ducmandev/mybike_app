// Phòng thí nghiệm Xác thực Dat Bike v1.15.1 & Đăng ký VMS (Certified Auth Lab).
//
// Màn hình chẩn đoán ĐỘC LẬP & CÔ LẬP HOÀN TOÀN:
// - Không can thiệp BleController, BleLogger, OTA hay các luồng người dùng sẵn có.
// - Chỉ đọc thông tin BLE (device, characteristics, firmwareVersion) ở chế độ
//   READ-ONLY khi người dùng bấm nút thử nghiệm BLE.
// - Thực thi quy trình Android Keystore P-256, VMS (vms.dat.bike) và BLE v1.15.1
//   một cách minh bạch, ghi nhật ký chi tiết phục vụ chẩn đoán.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/ble/ble_controller.dart';
import '../../core/certified_auth/certified_auth_logger.dart';
import '../../core/certified_auth/certified_auth_models.dart';
import '../../core/certified_auth/certified_ble_session.dart';
import '../../core/certified_auth/hardware_key_channel.dart';
import '../../core/certified_auth/vms_attest_client.dart';
import '../../ui/app_theme.dart';
import '../../ui/widgets.dart';

enum _FirmwareChannel { prod, beta, dev }

class CertifiedAuthLabScreen extends ConsumerStatefulWidget {
  const CertifiedAuthLabScreen({
    super.key,
    this.hardwareKeyService,
    this.vmsAttestClient,
    this.bleSession,
    this.logger,
  });

  final HardwareKeyService? hardwareKeyService;
  final VmsAttestClient? vmsAttestClient;
  final CertifiedBleSession? bleSession;
  final CertifiedAuthLogger? logger;

  @override
  ConsumerState<CertifiedAuthLabScreen> createState() =>
      _CertifiedAuthLabScreenState();
}

class _CertifiedAuthLabScreenState
    extends ConsumerState<CertifiedAuthLabScreen> {
  late final CertifiedAuthLogger _logger;
  late final bool _ownsLogger;
  late final HardwareKeyService _keyService;
  late final VmsAttestClient _vmsClient;
  late final bool _ownsVmsClient;

  // Cached BLE lab session keyed by connected device ID (created lazily ONLY on button tap).
  CertifiedBleSession? _lazyBleSession;
  String? _lazyBleDeviceId;
  int _lazyBleCharCount = -1;

  // Section expansion toggles (all open by default for fast diagnostics).
  bool _keystoreExpanded = true;
  bool _vmsExpanded = true;
  bool _vmsManualInputsExpanded = false;
  bool _bleExpanded = true;
  bool _logsExpanded = true;

  // Section 1: Keystore controllers & state
  final _keyAliasController =
      TextEditingController(text: kDefaultCertifiedKeyAlias);
  final _attestNonceController = TextEditingController();
  HardwareKeyInfo? _lastKeyInfo;
  HardwareSignature? _lastSignature;
  String? _lastKeyError;
  bool _keystoreBusy = false;

  // Section 2: VMS controllers & state
  final _bearerTokenController = TextEditingController();
  final _googleIdTokenController = TextEditingController();
  final _integrityTokenController = TextEditingController();
  final _boardMacController = TextEditingController();
  final _signerKeyIdController = TextEditingController(text: '1');
  final _bootNumberController = TextEditingController();
  _FirmwareChannel _firmwareChannel = _FirmwareChannel.prod;
  bool _vmsBusy = false;
  String? _lastVmsSummary;
  bool? _lastVmsOk;
  String? _lastFetchedNonce;
  PhoneCertificate? _lastPhoneCertificate;

  // Section 3: BLE v1.15.1 controllers & state
  final _ownerPasswordController = TextEditingController();
  final _phoneCertBase64Controller = TextEditingController();
  bool _bleBusy = false;
  CertifiedBleStatus? _lastBleStatus;

  // Section 4: Live Log Console filter & expanded entry tracking
  CertifiedLogCategory? _selectedCategory;
  final Set<int> _expandedLogIndices = <int>{};

  @override
  void initState() {
    super.initState();
    final externalLogger = widget.logger ??
        widget.vmsAttestClient?.logger ??
        widget.bleSession?.logger;
    if (externalLogger != null) {
      _logger = externalLogger;
      _ownsLogger = false;
    } else {
      _logger = CertifiedAuthLogger();
      _ownsLogger = true;
    }

    _keyService = widget.hardwareKeyService ??
        widget.vmsAttestClient?.hardwareKeyService ??
        widget.bleSession?.hardwareKeyService ??
        MethodChannelHardwareKeyService();

    if (widget.vmsAttestClient != null) {
      _vmsClient = widget.vmsAttestClient!;
      _ownsVmsClient = false;
    } else {
      _vmsClient = VmsAttestClient(
        hardwareKeyService: _keyService,
        logger: _logger,
      );
      _ownsVmsClient = true;
    }
  }

  @override
  void dispose() {
    _keyAliasController.dispose();
    _attestNonceController.dispose();
    _bearerTokenController.dispose();
    _googleIdTokenController.dispose();
    _integrityTokenController.dispose();
    _boardMacController.dispose();
    _signerKeyIdController.dispose();
    _bootNumberController.dispose();
    _ownerPasswordController.dispose();
    _phoneCertBase64Controller.dispose();
    if (_ownsVmsClient) {
      _vmsClient.close();
    }
    if (_ownsLogger) {
      _logger.dispose();
    }
    super.dispose();
  }

  String get _currentAlias {
    final trimmed = _keyAliasController.text.trim();
    return trimmed.isEmpty ? kDefaultCertifiedKeyAlias : trimmed;
  }

  String? _optionalText(TextEditingController c) {
    final v = c.text.trim();
    return v.isEmpty ? null : v;
  }

  void _showSnack(String message, {Color? backgroundColor}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: AppTypography.bodySm(color: AppColors.onPrimary),
        ),
        backgroundColor: backgroundColor ?? AppColors.onSurface,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ==================== SECTION 1: KEYSTORE ACTIONS ====================

  Future<void> _inspectKey() async {
    final alias = _currentAlias;
    final sw = Stopwatch()..start();
    setState(() {
      _keystoreBusy = true;
      _lastKeyError = null;
    });
    try {
      final info = await _keyService.getKeyInfo(alias: alias);
      sw.stop();
      _logger.info(
        CertifiedLogCategory.keystore,
        'keystore_inspect',
        info.exists
            ? 'Đã tìm thấy khóa P-256 "$alias" (${info.securityLevel}, ${info.certChainBase64.length} cert).'
            : 'Chưa tồn tại khóa P-256 với alias "$alias".',
        data: info.toJson(),
        durationMs: sw.elapsedMilliseconds,
      );
      if (mounted) {
        setState(() => _lastKeyInfo = info);
      }
    } catch (e, st) {
      sw.stop();
      _logger.error(
        'keystore_inspect',
        'Kiểm tra khóa thất bại: $e',
        category: CertifiedLogCategory.error,
        durationMs: sw.elapsedMilliseconds,
        err: e,
        stackTrace: st,
      );
      if (mounted) {
        setState(() => _lastKeyError = '$e');
      }
    } finally {
      if (mounted) setState(() => _keystoreBusy = false);
    }
  }

  Future<void> _generateKey() async {
    final alias = _currentAlias;
    final nonceInput = _optionalText(_attestNonceController);
    final sw = Stopwatch()..start();
    setState(() {
      _keystoreBusy = true;
      _lastKeyError = null;
    });
    try {
      final info = await _keyService.generateKey(
        alias: alias,
        challengeBase64: nonceInput,
      );
      sw.stop();
      _logger.info(
        CertifiedLogCategory.keystore,
        'keystore_generate',
        'Đã tạo khóa P-256 "$alias" (${info.securityLevel}, chain=${info.certChainBase64.length}${nonceInput != null ? ', kèm attestation nonce' : ''}).',
        data: info.toJson(),
        durationMs: sw.elapsedMilliseconds,
      );
      if (mounted) {
        setState(() {
          _lastKeyInfo = info;
          _lastSignature = null;
        });
      }
    } catch (e, st) {
      sw.stop();
      _logger.error(
        'keystore_generate',
        'Tạo khóa P-256 thất bại: $e',
        category: CertifiedLogCategory.error,
        durationMs: sw.elapsedMilliseconds,
        err: e,
        stackTrace: st,
      );
      if (mounted) {
        setState(() => _lastKeyError = '$e');
      }
    } finally {
      if (mounted) setState(() => _keystoreBusy = false);
    }
  }

  Future<void> _testSignPayload() async {
    final alias = _currentAlias;
    final sw = Stopwatch()..start();
    // Payload > 32B so it is never a bare digest (aligned with Module 1138).
    final payloadText =
        'datbike-v1.15.1-certified-auth-lab-test:${DateTime.now().toUtc().toIso8601String()}';
    final payloadBytes = Uint8List.fromList(utf8.encode(payloadText));
    setState(() {
      _keystoreBusy = true;
      _lastKeyError = null;
    });
    try {
      final sig = await _keyService.signPayload(
        payload: payloadBytes,
        alias: alias,
      );
      sw.stop();
      _logger.info(
        CertifiedLogCategory.keystore,
        'keystore_test_sign',
        'Ký thử ECDSA P-256 thành công (${sig.derBytes.length}B DER -> 64B raw r||s).',
        data: <String, dynamic>{
          'alias': alias,
          'payloadText': payloadText,
          'payloadByteLength': payloadBytes.length,
          'derSignatureBase64': sig.derSignatureBase64,
          'rawSignature64Hex': sig.rawSignature64Hex,
        },
        durationMs: sw.elapsedMilliseconds,
      );
      if (mounted) {
        setState(() => _lastSignature = sig);
      }
    } catch (e, st) {
      sw.stop();
      _logger.error(
        'keystore_test_sign',
        'Ký thử ECDSA P-256 thất bại: $e',
        category: CertifiedLogCategory.error,
        durationMs: sw.elapsedMilliseconds,
        err: e,
        stackTrace: st,
      );
      if (mounted) {
        setState(() => _lastKeyError = '$e');
      }
    } finally {
      if (mounted) setState(() => _keystoreBusy = false);
    }
  }

  Future<void> _deleteKey() async {
    final alias = _currentAlias;
    final sw = Stopwatch()..start();
    setState(() {
      _keystoreBusy = true;
      _lastKeyError = null;
    });
    try {
      final deleted = await _keyService.deleteKey(alias: alias);
      sw.stop();
      _logger.info(
        CertifiedLogCategory.keystore,
        'keystore_delete',
        deleted
            ? 'Đã xóa khóa P-256 "$alias" khỏi Android Keystore.'
            : 'Không tìm thấy khóa "$alias" để xóa.',
        data: <String, dynamic>{'alias': alias, 'deleted': deleted},
        durationMs: sw.elapsedMilliseconds,
      );
      if (mounted) {
        setState(() {
          _lastKeyInfo = HardwareKeyInfo(exists: false, alias: alias);
          _lastSignature = null;
        });
      }
    } catch (e, st) {
      sw.stop();
      _logger.error(
        'keystore_delete',
        'Xóa khóa thất bại: $e',
        category: CertifiedLogCategory.error,
        durationMs: sw.elapsedMilliseconds,
        err: e,
        stackTrace: st,
      );
      if (mounted) {
        setState(() => _lastKeyError = '$e');
      }
    } finally {
      if (mounted) setState(() => _keystoreBusy = false);
    }
  }

  // ==================== SECTION 2: VMS ACTIONS ====================

  bool get _isBetaChannel => _firmwareChannel == _FirmwareChannel.beta;
  bool get _isDevChannel => _firmwareChannel == _FirmwareChannel.dev;

  int get _parsedSignerKeyId {
    final v = int.tryParse(_signerKeyIdController.text.trim());
    return (v != null && v > 0) ? v : 1;
  }

  Future<void> _runVmsAction(Future<void> Function() action) async {
    setState(() => _vmsBusy = true);
    try {
      await action();
    } catch (e, st) {
      _logger.error(
        'vms_ui_action',
        'Lỗi gọi VMS: $e',
        category: CertifiedLogCategory.error,
        err: e,
        stackTrace: st,
      );
      if (mounted) {
        setState(() {
          _lastVmsOk = false;
          _lastVmsSummary = '$e';
        });
      }
    } finally {
      if (mounted) setState(() => _vmsBusy = false);
    }
  }

  Future<void> _runFullDiagnosticPipeline() async {
    await _runVmsAction(() async {
      final result = await _vmsClient.runFullRegistrationDiagnostic(
        integrityToken: _optionalText(_integrityTokenController),
        bearerTokenOverride: _optionalText(_bearerTokenController),
        googleIdTokenOverride: _optionalText(_googleIdTokenController),
        boardMac: _optionalText(_boardMacController),
        signerKeyId: _parsedSignerKeyId,
        bootNumberHex: _optionalText(_bootNumberController),
        beta: _isBetaChannel,
        dev: _isDevChannel,
        keyAlias: _currentAlias,
      );
      if (!mounted) return;
      setState(() {
        _lastVmsOk = result.overallSuccess;
        _lastVmsSummary = result.summary;
        if (result.nonce != null) {
          _lastFetchedNonce = result.nonce!.nonce;
        }
        if (result.phoneCertificateResult?.certificate != null) {
          _lastPhoneCertificate = result.phoneCertificateResult!.certificate;
          _phoneCertBase64Controller.text =
              result.phoneCertificateResult!.certificate!.rawBase64;
        }
      });
    });
  }

  Future<void> _fetchNonce() async {
    await _runVmsAction(() async {
      final res = await _vmsClient.fetchNonce();
      if (!mounted) return;
      setState(() {
        _lastVmsOk = true;
        _lastFetchedNonce = res.nonce;
        _lastVmsSummary =
            'HTTP ${res.httpStatus} — Nhận nonce (${res.nonceBytes.length}B, ${res.durationMs}ms)';
        if (_attestNonceController.text.trim().isEmpty) {
          _attestNonceController.text = res.nonce;
        }
      });
    });
  }

  Future<void> _registerDevice() async {
    await _runVmsAction(() async {
      final res = await _vmsClient.registerDevice(
        integrityToken: _optionalText(_integrityTokenController),
        googleIdToken: _optionalText(_googleIdTokenController),
        keyAlias: _currentAlias,
      );
      if (!mounted) return;
      setState(() {
        _lastVmsOk = res.ok;
        _lastVmsSummary =
            'HTTP ${res.httpStatus}${res.errorCode != null ? ' [${res.errorCode}]' : ''} — ${res.explanation}';
      });
    });
  }

  Future<void> _refreshAssertion() async {
    await _runVmsAction(() async {
      final res = await _vmsClient.refreshAssertion(keyAlias: _currentAlias);
      if (!mounted) return;
      setState(() {
        _lastVmsOk = res.ok;
        _lastVmsSummary =
            'HTTP ${res.httpStatus}${res.errorCode != null ? ' [${res.errorCode}]' : ''} — ${res.explanation}';
      });
    });
  }

  Future<void> _fetchFirmwareList() async {
    await _runVmsAction(() async {
      final res = await _vmsClient.fetchFirmwareList(
        beta: _isBetaChannel,
        dev: _isDevChannel,
        bearerTokenOverride: _optionalText(_bearerTokenController),
        googleIdTokenOverride: _optionalText(_googleIdTokenController),
      );
      if (!mounted) return;
      setState(() {
        _lastVmsOk = res.ok;
        _lastVmsSummary =
            'HTTP ${res.httpStatus} (${_firmwareChannel.name.toUpperCase()}) — ${res.version != null ? 'v${res.version} (${res.firmwares.length} board)' : res.explanation}';
      });
    });
  }

  Future<void> _requestPhoneCertificate() async {
    final boardMac = _optionalText(_boardMacController);
    if (boardMac == null) {
      _logger.warn(
        CertifiedLogCategory.vms,
        'vms_phone_cert_missing_mac',
        'Cần nhập Board MAC (12 ký tự hex) trong mục Tham số thủ công hoặc đọc từ BLE Step 3 trước khi yêu cầu Phone Certificate.',
      );
      setState(() {
        _vmsManualInputsExpanded = true;
        _lastVmsOk = false;
        _lastVmsSummary = 'Thiếu Board MAC (12 ký tự hex).';
      });
      return;
    }

    await _runVmsAction(() async {
      final res = await _vmsClient.requestPhoneCertificate(
        boardMac: boardMac,
        signerKeyId: _parsedSignerKeyId,
        bootNumberHex: _optionalText(_bootNumberController),
        bearerTokenOverride: _optionalText(_bearerTokenController),
        googleIdTokenOverride: _optionalText(_googleIdTokenController),
        keyAlias: _currentAlias,
      );
      if (!mounted) return;
      setState(() {
        _lastVmsOk = res.ok;
        _lastVmsSummary =
            'HTTP ${res.httpStatus} — ${res.certificate != null ? 'Nhận cert ${res.certificate!.kind.apiName} (${res.certificate!.rawBytes.length}B)' : res.explanation}';
        if (res.certificate != null) {
          _lastPhoneCertificate = res.certificate;
          _phoneCertBase64Controller.text = res.certificate!.rawBase64;
        }
      });
    });
  }

  // ==================== SECTION 3: BLE LAB ACTIONS (READ-ONLY FROM bleProvider) ====================

  CertifiedBleSession? _resolveBleSessionForAction() {
    if (widget.bleSession != null) {
      return widget.bleSession!;
    }
    // Strictly READ-ONLY access to bleProvider state — never mutates BleController!
    final bleState = ref.read(bleProvider);
    final device = bleState.device;
    if (device == null) {
      _logger.warn(
        CertifiedLogCategory.ble,
        'ble_not_connected',
        'Chưa có xe BLE nào đang kết nối. Hãy kết nối xe từ màn hình chính trước khi chạy bài thử BLE Lab.',
        data: <String, dynamic>{'phase': bleState.phase.name},
      );
      if (mounted) {
        setState(() {
          _lastBleStatus = CertifiedBleStatus(
            protocol: selectAccessProtocol(bleState.firmwareVersion),
            mode: CertifiedAuthMode.none,
            firmwareVersion: bleState.firmwareVersion,
            summary: 'Chưa kết nối xe BLE (phase=${bleState.phase.name}).',
            error: const CertifiedBleError(
              code: 'NO_CONNECTED_DEVICE',
              message: 'Chưa có thiết bị BLE kết nối.',
            ),
          );
        });
      }
      return null;
    }

    final deviceId = device.remoteId.str;
    final chars = bleState.characteristics;
    if (_lazyBleSession == null ||
        _lazyBleDeviceId != deviceId ||
        _lazyBleCharCount != chars.length) {
      _lazyBleDeviceId = deviceId;
      _lazyBleCharCount = chars.length;
      _lazyBleSession = CertifiedBleSession(
        transport: FlutterBlueCertifiedTransport(
          device: device,
          characteristics: chars,
        ),
        hardwareKeyService: _keyService,
        logger: _logger,
        defaultKeyAlias: _currentAlias,
      );
    }
    return _lazyBleSession;
  }

  Future<void> _runBleInspect() async {
    final session = _resolveBleSessionForAction();
    if (session == null) return;
    setState(() => _bleBusy = true);
    try {
      final status = await session.inspectBikeProtocol();
      if (!mounted) return;
      setState(() => _lastBleStatus = status);
      if (status.boardMacHex != null &&
          _boardMacController.text.trim().isEmpty) {
        _boardMacController.text = status.boardMacHex!;
      }
    } catch (e, st) {
      _logger.error(
        'ble_inspect_protocol',
        'Lỗi kiểm tra giao thức BLE: $e',
        category: CertifiedLogCategory.error,
        err: e,
        stackTrace: st,
      );
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  Future<void> _runLimitedModeAuth() async {
    final session = _resolveBleSessionForAction();
    if (session == null) return;
    final password = _ownerPasswordController.text;
    if (password.isEmpty) {
      _logger.warn(
        CertifiedLogCategory.ble,
        'ble_limited_missing_password',
        'Vui lòng nhập Mật khẩu chủ xe (Owner Password) trước khi thử Limited Mode.',
      );
      _showSnack('Vui lòng nhập Mật khẩu chủ xe (Owner Password)');
      return;
    }
    setState(() => _bleBusy = true);
    try {
      final status =
          await session.runLimitedModeOwnerAuth(ownerPassword: password);
      if (!mounted) return;
      setState(() => _lastBleStatus = status);
    } catch (e, st) {
      _logger.error(
        'ble_limited_mode_auth',
        'Lỗi thử Limited Mode: $e',
        category: CertifiedLogCategory.error,
        err: e,
        stackTrace: st,
      );
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  Future<void> _runFullModeAuth() async {
    final session = _resolveBleSessionForAction();
    if (session == null) return;

    final rawCertText =
        _phoneCertBase64Controller.text.replaceAll(RegExp(r'\s+'), '');
    Uint8List certBytes;
    if (rawCertText.isNotEmpty) {
      try {
        certBytes = Uint8List.fromList(base64Decode(rawCertText));
      } catch (e) {
        _logger.error(
          'ble_full_mode_auth',
          'Phone Certificate Base64 không hợp lệ: $e',
          category: CertifiedLogCategory.error,
        );
        _showSnack('Phone Certificate Base64 không hợp lệ',
            backgroundColor: AppColors.error);
        return;
      }
    } else if (_lastPhoneCertificate != null) {
      certBytes = _lastPhoneCertificate!.rawBytes;
    } else {
      _logger.warn(
        CertifiedLogCategory.ble,
        'ble_full_missing_cert',
        'Vui lòng dán Phone Certificate (Base64 139B/155B) hoặc lấy từ Bước 2 trước khi thử Full Mode.',
      );
      _showSnack('Cần Phone Certificate Base64 từ Bước 2 hoặc dán thủ công');
      return;
    }

    setState(() => _bleBusy = true);
    try {
      final status = await session.runFullModeCertifiedAuth(
        phoneCertificateBytes: certBytes,
        keyAlias: _currentAlias,
        ownerPassword: _optionalText(_ownerPasswordController),
      );
      if (!mounted) return;
      setState(() => _lastBleStatus = status);
      if (status.boardMacHex != null &&
          _boardMacController.text.trim().isEmpty) {
        _boardMacController.text = status.boardMacHex!;
      }
    } catch (e, st) {
      _logger.error(
        'ble_full_mode_auth',
        'Lỗi thử Full Mode: $e',
        category: CertifiedLogCategory.error,
        err: e,
        stackTrace: st,
      );
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  // ==================== SECTION 4: LOG CONSOLE ACTIONS ====================

  List<CertifiedLogEntry> _filteredEntries(List<CertifiedLogEntry> all) {
    final cat = _selectedCategory;
    if (cat == null) return all;
    if (cat == CertifiedLogCategory.error) {
      return all
          .where((e) =>
              e.category == CertifiedLogCategory.error ||
              e.level == CertifiedLogLevel.error)
          .toList(growable: false);
    }
    return all.where((e) => e.category == cat).toList(growable: false);
  }

  Future<void> _copyAllLogs() async {
    final text = _logger.exportAsText(
      redactSecrets: true,
      category: _selectedCategory,
    );
    await Clipboard.setData(ClipboardData(text: text));
    _showSnack(
      'Đã sao chép nhật ký (đã ẩn token nhạy cảm)',
      backgroundColor: AppColors.tertiary,
    );
  }

  void _clearLogs() {
    _logger.clear();
    setState(() => _expandedLogIndices.clear());
  }

  Rect? _shareOrigin() {
    final box = context.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize) {
      return box.localToGlobal(Offset.zero) & box.size;
    }
    final size = MediaQuery.of(context).size;
    return Rect.fromLTWH(0, 0, size.width, size.height / 2);
  }

  Future<void> _exportJsonlLogs() async {
    try {
      final file = await _logger.writeExportSnapshotFile(redactSecrets: true);
      if (file != null && file.existsSync()) {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path)],
            text: 'Dat Bike v1.15.1 Certified Auth Lab JSONL Log',
            sharePositionOrigin: _shareOrigin(),
          ),
        );
        return;
      }
      final jsonl = _logger.exportAsJsonl(redactSecrets: true);
      await SharePlus.instance.share(
        ShareParams(
          text: jsonl.isEmpty
              ? '# Dat Bike Certified Auth Lab — Chưa có log'
              : jsonl,
          subject: 'Dat Bike v1.15.1 Certified Auth Lab JSONL Log',
          sharePositionOrigin: _shareOrigin(),
        ),
      );
    } catch (e) {
      _showSnack('Xuất JSONL thất bại: $e', backgroundColor: AppColors.error);
    }
  }

  // ==================== BUILD ====================

  @override
  Widget build(BuildContext context) {
    final bleSummary = ref.watch(
      bleProvider.select(
        (s) => (
          phase: s.phase,
          bikeName: s.bikeName,
          firmwareVersion: s.firmwareVersion,
          hasDevice: s.device != null,
          characteristicCount: s.characteristics.length,
        ),
      ),
    );

    final effectiveFw =
        _lastBleStatus?.firmwareVersion ?? bleSummary.firmwareVersion;
    final effectiveProtocol =
        _lastBleStatus?.protocol ?? selectAccessProtocol(effectiveFw);

    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        title: Text(
          'XÁC THỰC v1.15.1 (LAB)',
          style: GoogleFonts.spaceGrotesk(
            fontWeight: FontWeight.w700,
            fontSize: 17,
            color: AppColors.textPrimary,
          ),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Center(
              child: StatusPill(
                label: 'ISOLATED',
                color: AppColors.amber,
                icon: Icons.science_rounded,
              ),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildInfoBanner(),
              const SizedBox(height: 16),
              _buildKeystoreSection(),
              const SizedBox(height: 14),
              _buildVmsSection(),
              const SizedBox(height: 14),
              _buildBleSection(
                blePhase: bleSummary.phase,
                bikeName: bleSummary.bikeName,
                hasDevice: bleSummary.hasDevice || widget.bleSession != null,
                characteristicCount: bleSummary.characteristicCount,
                effectiveFw: effectiveFw,
                effectiveProtocol: effectiveProtocol,
              ),
              const SizedBox(height: 14),
              _buildLiveLogConsoleSection(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInfoBanner() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.amber.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: AppColors.amber.withValues(alpha: 0.35),
          width: 1,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.amber.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(
              Icons.science_outlined,
              color: AppColors.amber,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Phòng thí nghiệm chẩn đoán cô lập v1.15.1',
                  style: AppTypography.labelLg(color: AppColors.textPrimary),
                ),
                const SizedBox(height: 4),
                Text(
                  'Công cụ thử nghiệm độc lập cho Android Keystore P-256, đăng ký VMS và xác thực BLE v1.15.1 — hoàn toàn không ảnh hưởng đến tính năng thông thường của ứng dụng.\n'
                  'Lưu ý: Máy chủ Dat Bike VMS (vms.dat.bike) xác minh danh tính gói qua Play Integrity / Keystore, nên bước đăng ký từ gói vn.mybike.mybike_app sẽ ghi nhận đúng phản hồi từ chối thực tế của máy chủ trừ khi bạn cung cấp session token hợp lệ.',
                  style: AppTypography.bodySm(color: AppColors.textDim)
                      .copyWith(height: 1.4),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCollapsibleSection({
    required Key sectionKey,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required bool expanded,
    required VoidCallback onToggle,
    Widget? trailingPill,
    required Widget child,
  }) {
    return Panel(
      key: sectionKey,
      padding: EdgeInsets.zero,
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.vertical(
              top: const Radius.circular(20),
              bottom: Radius.circular(expanded ? 0 : 20),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
              child: Row(
                children: [
                  TemplateBadgeIcon(
                    icon: icon,
                    color: iconColor,
                    size: 38,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: AppTypography.labelLg(
                            color: AppColors.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: AppTypography.bodySm(color: AppColors.textDim)
                              .copyWith(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  if (trailingPill != null) ...[
                    const SizedBox(width: 8),
                    trailingPill,
                  ],
                  const SizedBox(width: 4),
                  Icon(
                    expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    color: AppColors.textDim,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            const Divider(color: AppColors.panelBorder, height: 1),
            Padding(
              padding: const EdgeInsets.all(16),
              child: child,
            ),
          ],
        ],
      ),
    );
  }

  // ==================== SECTION 1 UI ====================

  Widget _buildKeystoreSection() {
    final keyPill = _lastKeyInfo == null
        ? null
        : StatusPill(
            label: _lastKeyInfo!.exists
                ? _lastKeyInfo!.securityLevel
                : 'CHƯA CÓ KHÓA',
            color: _lastKeyInfo!.exists ? AppColors.mint : AppColors.textMuted,
          );

    return _buildCollapsibleSection(
      sectionKey: const ValueKey('section_keystore'),
      icon: Icons.vpn_key_rounded,
      iconColor: AppColors.primary,
      title: '1. Khóa phần cứng P-256 (Android Keystore)',
      subtitle: 'Tạo khóa EC secp256r1, chứng thực Key Attestation & ký ECDSA',
      expanded: _keystoreExpanded,
      onToggle: () => setState(() => _keystoreExpanded = !_keystoreExpanded),
      trailingPill: keyPill,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: _LabTextField(
                  controller: _keyAliasController,
                  label: 'Alias khóa Keystore',
                  hint: kDefaultCertifiedKeyAlias,
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: 'Tạo alias ngẫu nhiên dạng db_<uuidv4>',
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: _keystoreBusy
                      ? null
                      : () {
                          _keyAliasController.text = generateDatBikeKeyAlias();
                        },
                  child: const Icon(Icons.casino_outlined, size: 20),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _LabTextField(
            controller: _attestNonceController,
            label: 'Attestation Nonce tùy chọn (Base64 / Base64Url)',
            hint: 'Để trống nếu không gắn challenge hoặc lấy từ GET /attest/nonce',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _ActionChipButton(
                key: const ValueKey('btn_keystore_inspect'),
                icon: Icons.search_rounded,
                label: 'Kiểm tra khóa',
                onPressed: _keystoreBusy ? null : _inspectKey,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_keystore_generate'),
                icon: Icons.add_moderator_outlined,
                label: 'Tạo khóa P-256',
                primary: true,
                onPressed: _keystoreBusy ? null : _generateKey,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_keystore_sign'),
                icon: Icons.draw_outlined,
                label: 'Thử ký ECDSA P-256',
                onPressed: _keystoreBusy ? null : _testSignPayload,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_keystore_delete'),
                icon: Icons.delete_outline_rounded,
                label: 'Xóa khóa',
                danger: true,
                onPressed: _keystoreBusy ? null : _deleteKey,
              ),
            ],
          ),
          if (_keystoreBusy) ...[
            const SizedBox(height: 10),
            const LinearProgressIndicator(),
          ],
          if (_lastKeyError != null) ...[
            const SizedBox(height: 10),
            NoticeBanner(color: AppColors.error, text: _lastKeyError!),
          ],
          if (_lastKeyInfo != null) ...[
            const SizedBox(height: 12),
            _CodeInfoCard(
              title: 'Trạng thái khóa (${_lastKeyInfo!.alias})',
              rows: [
                ('Tồn tại', _lastKeyInfo!.exists ? 'Có' : 'Không'),
                ('Mức bảo mật', _lastKeyInfo!.securityLevel),
                (
                  'Chuỗi chứng chỉ',
                  '${_lastKeyInfo!.certChainBase64.length} chứng chỉ X.509'
                ),
                if (_lastKeyInfo!.publicKeySpkiBase64 != null)
                  (
                    'SPKI DER (Base64)',
                    _lastKeyInfo!.publicKeySpkiBase64!,
                  ),
                if (_lastKeyInfo!.publicKeyUncompressedHex != null)
                  (
                    'Uncompressed 65B (Hex)',
                    _lastKeyInfo!.publicKeyUncompressedHex!,
                  ),
              ],
            ),
          ],
          if (_lastSignature != null) ...[
            const SizedBox(height: 10),
            _CodeInfoCard(
              title: 'Kết quả ký thử ECDSA P-256',
              rows: [
                ('DER (Base64)', _lastSignature!.derSignatureBase64),
                ('Raw 64B r||s (Hex)', _lastSignature!.rawSignature64Hex),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ==================== SECTION 2 UI ====================

  Widget _buildVmsSection() {
    final hasSession = _vmsClient.currentSessionToken != null &&
        _vmsClient.currentSessionToken!.isNotEmpty;

    return _buildCollapsibleSection(
      sectionKey: const ValueKey('section_vms'),
      icon: Icons.cloud_sync_rounded,
      iconColor: AppColors.secondary,
      title: '2. Đăng ký & Xác thực VMS (vms.dat.bike)',
      subtitle: 'Attestation nonce, register, assertion, firmware & phone cert',
      expanded: _vmsExpanded,
      onToggle: () => setState(() => _vmsExpanded = !_vmsExpanded),
      trailingPill: StatusPill(
        label: hasSession ? 'CÓ SESSION' : 'CHƯA ĐĂNG KÝ',
        color: hasSession ? AppColors.mint : AppColors.textMuted,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            key: const ValueKey('btn_vms_full_pipeline'),
            onPressed: _vmsBusy ? null : _runFullDiagnosticPipeline,
            icon: _vmsBusy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.onPrimary,
                    ),
                  )
                : const Icon(Icons.play_arrow_rounded),
            label: const Text('Chạy toàn bộ quy trình chẩn đoán'),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Text(
                'Kênh Firmware:',
                style: AppTypography.labelMd(color: AppColors.textDim),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  children: _FirmwareChannel.values.map((channel) {
                    final selected = _firmwareChannel == channel;
                    final label = switch (channel) {
                      _FirmwareChannel.prod => 'Prod',
                      _FirmwareChannel.beta => 'Beta',
                      _FirmwareChannel.dev => 'Dev',
                    };
                    return ChoiceChip(
                      key: ValueKey('chip_fw_${channel.name}'),
                      label: Text(label),
                      selected: selected,
                      onSelected: _vmsBusy
                          ? null
                          : (_) => setState(() => _firmwareChannel = channel),
                      visualDensity: VisualDensity.compact,
                    );
                  }).toList(),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _ActionChipButton(
                key: const ValueKey('btn_vms_nonce'),
                icon: Icons.confirmation_number_outlined,
                label: 'GET /attest/nonce',
                onPressed: _vmsBusy ? null : _fetchNonce,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_vms_register'),
                icon: Icons.app_registration_rounded,
                label: 'POST /attest/register',
                onPressed: _vmsBusy ? null : _registerDevice,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_vms_assertion'),
                icon: Icons.verified_user_outlined,
                label: 'POST /attest/assertion',
                onPressed: _vmsBusy ? null : _refreshAssertion,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_vms_firmware'),
                icon: Icons.system_update_alt_rounded,
                label: 'GET /firmware',
                onPressed: _vmsBusy ? null : _fetchFirmwareList,
              ),
              _ActionChipButton(
                key: const ValueKey('btn_vms_phone_cert'),
                icon: Icons.badge_outlined,
                label: 'Request Phone Certificate',
                onPressed: _vmsBusy ? null : _requestPhoneCertificate,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: AppColors.panelSecondary,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.panelBorderBright),
            ),
            child: Column(
              children: [
                InkWell(
                  key: const ValueKey('btn_toggle_vms_manual_inputs'),
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => setState(
                    () => _vmsManualInputsExpanded = !_vmsManualInputsExpanded,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.tune_rounded,
                          size: 18,
                          color: AppColors.textDim,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Tham số thủ công tùy chọn (Bearer, Google ID, Play Integrity, Board MAC)',
                            style: AppTypography.labelMd(
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ),
                        Icon(
                          _vmsManualInputsExpanded
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          color: AppColors.textDim,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_vmsManualInputsExpanded) ...[
                  const Divider(height: 1, color: AppColors.panelBorderBright),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      children: [
                        _LabTextField(
                          controller: _bearerTokenController,
                          label: 'Bearer Token (tùy chọn)',
                          hint: 'eyJhbGciOi... (được tự động ẩn khi xuất log)',
                        ),
                        const SizedBox(height: 8),
                        _LabTextField(
                          controller: _googleIdTokenController,
                          label: 'X-Google-ID-Token (tùy chọn, dùng cho kênh Dev)',
                          hint: 'Google ID token (nếu có)',
                        ),
                        const SizedBox(height: 8),
                        _LabTextField(
                          controller: _integrityTokenController,
                          label: 'Play Integrity Token (tùy chọn)',
                          hint: 'Token từ Google Play Integrity API (nếu có)',
                        ),
                        const SizedBox(height: 8),
                        _LabTextField(
                          controller: _boardMacController,
                          label: 'Board MAC (12 ký tự hex)',
                          hint: 'VD: aabbccddeeff',
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              flex: 2,
                              child: _LabTextField(
                                controller: _signerKeyIdController,
                                label: 'Signer Key ID',
                                hint: '1',
                                keyboardType: TextInputType.number,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 5,
                              child: _LabTextField(
                                controller: _bootNumberController,
                                label: 'Boot Number (32 hex, tùy chọn)',
                                hint: 'Tự dùng 32 số 0 nếu để trống',
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (_lastVmsSummary != null) ...[
            const SizedBox(height: 12),
            NoticeBanner(
              color: _lastVmsOk == true ? AppColors.mint : AppColors.amber,
              text: _lastVmsSummary!,
            ),
          ],
          if (_lastFetchedNonce != null || _lastPhoneCertificate != null) ...[
            const SizedBox(height: 10),
            _CodeInfoCard(
              title: 'Dữ liệu VMS gần nhất',
              rows: [
                if (_lastFetchedNonce != null)
                  ('Nonce mới nhất', _lastFetchedNonce!),
                if (_lastPhoneCertificate != null) ...[
                  ('Phone Cert Kind', _lastPhoneCertificate!.kind.apiName),
                  (
                    'Board MAC / Signer',
                    '${_lastPhoneCertificate!.boardMacHex} (keyId=${_lastPhoneCertificate!.signerKeyId})'
                  ),
                  (
                    'Kích thước',
                    '${_lastPhoneCertificate!.rawBytes.length} bytes'
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ==================== SECTION 3 UI ====================

  Widget _buildBleSection({
    required BlePhase blePhase,
    required String? bikeName,
    required bool hasDevice,
    required int characteristicCount,
    required String? effectiveFw,
    required AccessProtocol effectiveProtocol,
  }) {
    final protocolColor = switch (effectiveProtocol) {
      AccessProtocol.certified => AppColors.mint,
      AccessProtocol.legacy => AppColors.amber,
      AccessProtocol.unknown => AppColors.textMuted,
    };
    final protocolLabel = switch (effectiveProtocol) {
      AccessProtocol.certified => 'CERTIFIED ≥1.15.1',
      AccessProtocol.legacy => 'LEGACY <1.15.1',
      AccessProtocol.unknown => 'CHƯA RÕ FW',
    };

    return _buildCollapsibleSection(
      sectionKey: const ValueKey('section_ble'),
      icon: Icons.bluetooth_searching_rounded,
      iconColor: AppColors.mint,
      title: '3. Xác thực BLE v1.15.1 (Certified / Limited Mode)',
      subtitle: 'Đọc READ-ONLY từ kết nối BLE hiện tại, không sửa BleController',
      expanded: _bleExpanded,
      onToggle: () => setState(() => _bleExpanded = !_bleExpanded),
      trailingPill: StatusPill(
        label: protocolLabel,
        color: protocolColor,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.panelSecondary,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.panelBorderBright),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      hasDevice
                          ? Icons.bluetooth_connected_rounded
                          : Icons.bluetooth_disabled_rounded,
                      size: 18,
                      color: hasDevice ? AppColors.mint : AppColors.textMuted,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        widget.bleSession != null
                            ? 'BLE Transport: ${widget.bleSession!.transport.deviceName}'
                            : (hasDevice
                                ? 'Đang liên kết: ${bikeName ?? "Dat Bike"} (${blePhase.name}, $characteristicCount chars)'
                                : 'Chưa kết nối xe BLE (phase=${blePhase.name})'),
                        style: AppTypography.labelMd(
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    StatusPill(
                      label: 'FW: ${effectiveFw ?? "Chưa đọc"}',
                      color: AppColors.primary,
                    ),
                    StatusPill(
                      label: 'selectAccessProtocol: ${effectiveProtocol.name}',
                      color: protocolColor,
                    ),
                    if (_lastBleStatus != null)
                      StatusPill(
                        label: 'Mode: ${_lastBleStatus!.mode.name}',
                        color: _lastBleStatus!.mode == CertifiedAuthMode.full
                            ? AppColors.mint
                            : AppColors.secondary,
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _ActionChipButton(
            key: const ValueKey('btn_ble_inspect'),
            icon: Icons.fact_check_outlined,
            label: 'Kiểm tra giao thức & GATT',
            primary: true,
            onPressed: _bleBusy ? null : _runBleInspect,
          ),
          const SizedBox(height: 12),
          _LabTextField(
            controller: _ownerPasswordController,
            label: 'Mật khẩu chủ xe (Owner Password)',
            hint: 'Nhập mật khẩu chủ xe (tối đa 32 byte UTF-8)',
            obscureText: true,
          ),
          const SizedBox(height: 8),
          _ActionChipButton(
            key: const ValueKey('btn_ble_limited'),
            icon: Icons.lock_open_rounded,
            label: 'Thử Limited Mode (Owner Password)',
            onPressed: _bleBusy ? null : _runLimitedModeAuth,
          ),
          const SizedBox(height: 12),
          _LabTextField(
            controller: _phoneCertBase64Controller,
            label: 'Phone Certificate (Base64 139B / 155B)',
            hint: 'Tự điền từ Bước 2 hoặc dán chuỗi Base64 chứng chỉ',
            maxLines: 2,
          ),
          const SizedBox(height: 8),
          _ActionChipButton(
            key: const ValueKey('btn_ble_full'),
            icon: Icons.verified_rounded,
            label: 'Thử Full Mode (Phone Certificate + P-256)',
            onPressed: _bleBusy ? null : _runFullModeAuth,
          ),
          if (_bleBusy) ...[
            const SizedBox(height: 10),
            const LinearProgressIndicator(),
          ],
          if (_lastBleStatus != null) ...[
            const SizedBox(height: 12),
            _CodeInfoCard(
              title: 'Kết quả BLE Lab gần nhất',
              rows: [
                ('Tóm tắt', _lastBleStatus!.summary),
                ('Giao thức', _lastBleStatus!.protocol.name),
                ('Chế độ', _lastBleStatus!.mode.name),
                if (_lastBleStatus!.lastResult != null)
                  (
                    'BleAccessResult',
                    '${_lastBleStatus!.lastResult!.wireName} (${_lastBleStatus!.lastResult!.code})',
                  ),
                if (_lastBleStatus!.boardMacHex != null)
                  ('Board MAC', _lastBleStatus!.boardMacHex!),
                if (_lastBleStatus!.signerKeyId != null)
                  ('Signer Key ID', '${_lastBleStatus!.signerKeyId}'),
                if (_lastBleStatus!.bootNumberHex != null)
                  ('Boot Number', _lastBleStatus!.bootNumberHex!),
                (
                  'GATT v1.15.1',
                  'Owner=${_lastBleStatus!.hasOwnerCharacteristic}, CertAuth=${_lastBleStatus!.hasCertifiedAuthCharacteristic}, FastOTA=${_lastBleStatus!.hasFastOtaService}',
                ),
                if (_lastBleStatus!.error != null)
                  (
                    'Lỗi',
                    '${_lastBleStatus!.error!.code}: ${_lastBleStatus!.error!.message}',
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ==================== SECTION 4 UI ====================

  Widget _buildLiveLogConsoleSection() {
    return ListenableBuilder(
      listenable: _logger,
      builder: (context, _) {
        final allEntries = _logger.entries;
        final filtered = _filteredEntries(allEntries);
        final displayed = filtered.reversed.toList(growable: false);

        return _buildCollapsibleSection(
          sectionKey: const ValueKey('section_logs'),
          icon: Icons.terminal_rounded,
          iconColor: AppColors.primaryContainer,
          title: '4. Nhật ký chi tiết (Live Log Console)',
          subtitle: 'Ghi thời gian thực mọi bước Keystore, VMS & BLE (ẩn token khi xuất)',
          expanded: _logsExpanded,
          onToggle: () => setState(() => _logsExpanded = !_logsExpanded),
          trailingPill: StatusPill(
            label: '${filtered.length}/${allEntries.length}',
            color: AppColors.primary,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _buildFilterChip(null, 'Tất cả'),
                  _buildFilterChip(CertifiedLogCategory.keystore, 'KEYSTORE'),
                  _buildFilterChip(CertifiedLogCategory.vms, 'VMS'),
                  _buildFilterChip(CertifiedLogCategory.ble, 'BLE'),
                  _buildFilterChip(CertifiedLogCategory.error, 'ERROR'),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _ActionChipButton(
                    key: const ValueKey('btn_logs_copy'),
                    icon: Icons.copy_all_rounded,
                    label: 'Sao chép tất cả',
                    onPressed: allEntries.isEmpty ? null : _copyAllLogs,
                  ),
                  _ActionChipButton(
                    key: const ValueKey('btn_logs_clear'),
                    icon: Icons.delete_sweep_outlined,
                    label: 'Xóa log',
                    danger: true,
                    onPressed: allEntries.isEmpty ? null : _clearLogs,
                  ),
                  _ActionChipButton(
                    key: const ValueKey('btn_logs_export'),
                    icon: Icons.ios_share_rounded,
                    label: 'Xuất JSONL',
                    onPressed: allEntries.isEmpty ? null : _exportJsonlLogs,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (displayed.isEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 22,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.panelSecondary,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: AppColors.panelBorderBright),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    allEntries.isEmpty
                        ? 'Chưa có nhật ký. Hãy chạy một thao tác Keystore, VMS hoặc BLE ở trên.'
                        : 'Không có bản ghi nào khớp bộ lọc hiện tại.',
                    textAlign: TextAlign.center,
                    style: AppTypography.bodySm(color: AppColors.textMuted),
                  ),
                )
              else
                ListView.separated(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: displayed.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, idx) {
                    final entry = displayed[idx];
                    final stableKey =
                        entry.timestamp.microsecondsSinceEpoch ^
                            entry.step.hashCode ^
                            entry.message.hashCode;
                    final isExpanded = _expandedLogIndices.contains(stableKey);
                    return _LogEntryTile(
                      entry: entry,
                      expanded: isExpanded,
                      onToggle: () {
                        setState(() {
                          if (isExpanded) {
                            _expandedLogIndices.remove(stableKey);
                          } else {
                            _expandedLogIndices.add(stableKey);
                          }
                        });
                      },
                    );
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildFilterChip(CertifiedLogCategory? category, String label) {
    final selected = _selectedCategory == category;
    return ChoiceChip(
      key: ValueKey('filter_${category?.name ?? 'all'}'),
      label: Text(
        label,
        style: AppTypography.labelSm(
          color: selected ? AppColors.primary : AppColors.textDim,
          fontWeight: FontWeight.w700,
        ),
      ),
      selected: selected,
      selectedColor: AppColors.primary.withValues(alpha: 0.14),
      onSelected: (_) => setState(() => _selectedCategory = category),
      visualDensity: VisualDensity.compact,
    );
  }
}

// ==================== HELPER UI COMPONENTS ====================

class _LabTextField extends StatelessWidget {
  const _LabTextField({
    required this.controller,
    required this.label,
    required this.hint,
    this.obscureText = false,
    this.maxLines = 1,
    this.keyboardType,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final bool obscureText;
  final int maxLines;
  final TextInputType? keyboardType;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      obscureText: obscureText,
      maxLines: obscureText ? 1 : maxLines,
      keyboardType: keyboardType,
      style: AppTypography.bodySm(color: AppColors.textPrimary),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        labelStyle: AppTypography.labelMd(color: AppColors.textDim),
        hintStyle: AppTypography.bodySm(color: AppColors.textMuted),
        filled: true,
        fillColor: AppColors.panel,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 11,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: AppColors.panelBorderBright),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: AppColors.panelBorderBright),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: AppColors.primary, width: 1.4),
        ),
      ),
    );
  }
}

class _ActionChipButton extends StatelessWidget {
  const _ActionChipButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.primary = false,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool primary;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    if (primary) {
      return FilledButton.icon(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 40),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        onPressed: onPressed,
        icon: Icon(icon, size: 17),
        label: Text(label),
      );
    }

    final fg = danger ? AppColors.error : AppColors.textPrimary;
    final border = danger
        ? AppColors.error.withValues(alpha: 0.35)
        : AppColors.panelBorderBright;

    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        foregroundColor: fg,
        side: BorderSide(color: border),
        minimumSize: const Size(0, 40),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
      onPressed: onPressed,
      icon: Icon(icon, size: 17, color: onPressed == null ? null : fg),
      label: Text(label),
    );
  }
}

class _CodeInfoCard extends StatelessWidget {
  const _CodeInfoCard({
    required this.title,
    required this.rows,
  });

  final String title;
  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.panelSecondary,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.panelBorderBright),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: AppTypography.labelMd(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          for (final (k, v) in rows) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    k,
                    style: AppTypography.labelSm(color: AppColors.textMuted),
                  ),
                  const SizedBox(height: 1),
                  SelectableText(
                    v,
                    style: GoogleFonts.jetBrainsMono(
                      fontSize: 11.5,
                      color: AppColors.textPrimary,
                      height: 1.35,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _LogEntryTile extends StatelessWidget {
  const _LogEntryTile({
    required this.entry,
    required this.expanded,
    required this.onToggle,
  });

  final CertifiedLogEntry entry;
  final bool expanded;
  final VoidCallback onToggle;

  Color _categoryColor() {
    if (entry.level == CertifiedLogLevel.error ||
        entry.category == CertifiedLogCategory.error) {
      return AppColors.error;
    }
    return switch (entry.category) {
      CertifiedLogCategory.keystore => AppColors.primary,
      CertifiedLogCategory.vms => AppColors.secondary,
      CertifiedLogCategory.ble => AppColors.mint,
      CertifiedLogCategory.protocol => AppColors.amber,
      CertifiedLogCategory.error => AppColors.error,
    };
  }

  String _formatTime(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    final ms = local.millisecond.toString().padLeft(3, '0');
    return '$hh:$mm:$ss.$ms';
  }

  @override
  Widget build(BuildContext context) {
    final color = _categoryColor();
    final hasData = entry.data != null && entry.data!.isNotEmpty;
    final safeMessage = CertifiedAuthLogger.redactInlineSecrets(entry.message);

    return Container(
      decoration: BoxDecoration(
        color: AppColors.panelSecondary,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: entry.level == CertifiedLogLevel.error
              ? AppColors.error.withValues(alpha: 0.35)
              : AppColors.panelBorderBright,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: hasData ? onToggle : null,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      entry.category.name.toUpperCase(),
                      style: AppTypography.labelSm(
                        color: color,
                        fontWeight: FontWeight.w700,
                      ).copyWith(fontSize: 10),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      entry.step,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.jetBrainsMono(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ),
                  if (entry.durationMs != null) ...[
                    const SizedBox(width: 6),
                    Text(
                      '${entry.durationMs}ms',
                      style: AppTypography.labelSm(color: AppColors.textMuted),
                    ),
                  ],
                  const SizedBox(width: 6),
                  Text(
                    _formatTime(entry.timestamp),
                    style: GoogleFonts.jetBrainsMono(
                      fontSize: 10.5,
                      color: AppColors.textMuted,
                    ),
                  ),
                  if (hasData)
                    Icon(
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 16,
                      color: AppColors.textMuted,
                    ),
                ],
              ),
              const SizedBox(height: 5),
              Text(
                safeMessage,
                style: AppTypography.bodySm(color: AppColors.textPrimary)
                    .copyWith(fontSize: 12.5, height: 1.35),
              ),
              if (expanded && hasData) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppColors.onSurface,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SelectableText(
                    const JsonEncoder.withIndent('  ')
                        .convert(CertifiedAuthLogger.redactMap(entry.data!)),
                    style: GoogleFonts.jetBrainsMono(
                      fontSize: 11,
                      color: AppColors.onPrimary,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
