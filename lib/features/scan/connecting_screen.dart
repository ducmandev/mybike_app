// Connecting — Màn chuyển tiếp kết nối BLE & phản hồi xác thực phiên.

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/ble/ble_controller.dart';
import '../../core/ble/gatt.dart';
import '../../ui/app_theme.dart';
import '../../ui/widgets.dart';

class ConnectingScreen extends ConsumerStatefulWidget {
  const ConnectingScreen({super.key});

  @override
  ConsumerState<ConnectingScreen> createState() => _ConnectingScreenState();
}

class _ConnectingScreenState extends ConsumerState<ConnectingScreen> {
  String _detail = '';
  bool _failed = false;
  String? _errorText;
  BluetoothDevice? _device;
  String? _bikeName;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _doConnect());
  }

  Future<void> _doConnect() async {
    final args = ModalRoute.of(context)?.settings.arguments
        as Map<String, dynamic>?;
    _device ??= args?['device'] as BluetoothDevice?;
    _bikeName ??= (args?['bikeName'] ?? args?['name']) as String?;
    final device = _device;
    if (device == null) {
      if (mounted) Navigator.of(context).pushReplacementNamed('/scan');
      return;
    }

    setState(() {
      _failed = false;
      _errorText = null;
      _detail = 'Đang mở phiên GATT & xác thực…';
    });

    try {
      await ref.read(bleProvider.notifier).connect(device, name: _bikeName);
      if (!mounted) return;
      final latest = ref.read(bleProvider);
      if (latest.phase == BlePhase.connected && latest.isAuthorized) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      } else {
        setState(() {
          _failed = true;
          _errorText = latest.message ??
              'Chưa thể hoàn tất xác thực phiên Bluetooth với xe.';
          _detail = _errorText!;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _errorText = '$e';
        _detail = 'Lỗi kết nối: $e';
      });
    }
  }

  bool _isUnsupportedFirmwareIssue(BleState ble, String? overrideToken) {
    final fw = ble.firmwareVersion?.trim();
    if (fw != null &&
        fw.isNotEmpty &&
        Gatt.pairingTokenForFirmware(fw) == null &&
        (overrideToken == null || overrideToken.trim().isEmpty)) {
      return true;
    }
    final combined = '${_errorText ?? ''} ${ble.message ?? ''}'.toLowerCase();
    return combined.contains('pairing token') ||
        combined.contains('pairingtoken') ||
        combined.contains('versionuuid') ||
        combined.contains('custom token') ||
        combined.contains('1.16') ||
        combined.contains('firmware không hỗ trợ') ||
        combined.contains('unsupported firmware');
  }

  bool _isNfcPairingIssue(BleState ble) {
    final combined = '${_errorText ?? ''} ${ble.message ?? ''}'.toLowerCase();
    return combined.contains('nfc') ||
        combined.contains('thẻ') ||
        combined.contains('lần đầu') ||
        combined.contains('mật khẩu') ||
        combined.contains('password') ||
        combined.contains('bond') ||
        combined.contains('auth');
  }

  @override
  Widget build(BuildContext context) {
    final ble = ref.watch(bleProvider);
    final controller = ref.read(bleProvider.notifier);
    final overrideToken =
        ble.pairingTokenOverride ?? controller.pairingTokenOverride;
    final fwVersion = ble.firmwareVersion?.trim();
    final hasFw = fwVersion != null && fwVersion.isNotEmpty;
    final unsupportedFw = _isUnsupportedFirmwareIssue(ble, overrideToken);
    final needsNfcHint = _failed && !unsupportedFw && _isNfcPairingIssue(ble);

    final statusLine = _failed
        ? (_errorText ?? 'Không thể kết nối với xe')
        : ((ble.message != null && ble.message!.trim().isNotEmpty)
            ? ble.message!
            : (_detail.isEmpty
                ? 'Đang khởi tạo kết nối Bluetooth bảo mật…'
                : _detail));

    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: 96,
                      height: 96,
                      child: _failed
                          ? Container(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppColors.error.withValues(alpha: 0.10),
                                border: Border.all(
                                  color: AppColors.error.withValues(alpha: 0.35),
                                  width: 2,
                                ),
                              ),
                            )
                          : const CircularProgressIndicator(
                              strokeWidth: 3,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                  AppColors.primary),
                              backgroundColor: AppColors.panelSecondary,
                            ),
                    ),
                    Icon(
                      _failed
                          ? Icons.bluetooth_disabled_rounded
                          : Icons.electric_moped_rounded,
                      size: 44,
                      color: _failed ? AppColors.error : AppColors.primary,
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                Text(
                  _bikeName ?? ble.bikeName ?? 'Xe Dat Bike',
                  textAlign: TextAlign.center,
                  style: GoogleFonts.spaceGrotesk(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
                if (hasFw) ...[
                  const SizedBox(height: 8),
                  StatusPill(
                    label: 'Firmware v$fwVersion',
                    color: unsupportedFw ? AppColors.amber : AppColors.primary,
                  ),
                ],
                const SizedBox(height: 10),
                Text(
                  statusLine,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 13.5,
                    color: _failed ? AppColors.error : AppColors.textDim,
                    fontWeight: _failed ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),

                if (unsupportedFw) ...[
                  const SizedBox(height: 20),
                  Panel(
                    padding: const EdgeInsets.all(16),
                    borderRadius: 18,
                    borderColor: AppColors.amber,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.key_off_rounded,
                                size: 18, color: AppColors.amber),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'FIRMWARE CHƯA CÓ PAIRING TOKEN MẶC ĐỊNH',
                                style: GoogleFonts.spaceGrotesk(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12,
                                  color: AppColors.amber,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Ứng dụng hỗ trợ sẵn firmware 1.14.0, 1.14.1 và 1.15.0. '
                          'Với firmware mới hơn${hasFw ? ' (v$fwVersion)' : ' (1.16+)'}, '
                          'vui lòng nhập Custom Pairing Token trong Cài đặt xe → Nâng cao rồi thử kết nối lại.',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 12.5,
                            color: AppColors.textDim,
                            height: 1.45,
                          ),
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: AppColors.amber,
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            icon: const Icon(Icons.tune_rounded, size: 18),
                            label: Text(
                              'NHẬP CUSTOM PAIRING TOKEN',
                              style: GoogleFonts.spaceGrotesk(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            onPressed: () {
                              Navigator.of(context).pushNamed('/settings');
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else if (needsNfcHint) ...[
                  const SizedBox(height: 20),
                  Panel(
                    padding: const EdgeInsets.all(16),
                    borderRadius: 18,
                    borderColor: AppColors.primary,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.nfc_rounded,
                                size: 18, color: AppColors.primary),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'CẦN QUẸT THẺ NFC ĐỂ GHÉP ĐÔI LẦN ĐẦU',
                                style: GoogleFonts.spaceGrotesk(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12,
                                  color: AppColors.primary,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Nếu đây là lần đầu ghép đôi điện thoại này (hoặc xe vừa đổi mật khẩu), '
                          'hãy quẹt thẻ NFC mở khóa xe và giữ điện thoại cách xe dưới 2 mét rồi bấm Thử lại.',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 12.5,
                            color: AppColors.textDim,
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                if (_failed) ...[
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () =>
                              Navigator.of(context).pushReplacementNamed('/scan'),
                          child: Text(
                            'QUÉT LẠI',
                            style: GoogleFonts.spaceGrotesk(
                              fontWeight: FontWeight.w700,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: _doConnect,
                          child: Text(
                            'THỬ LẠI',
                            style: GoogleFonts.spaceGrotesk(
                              fontWeight: FontWeight.w700,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],

                const SizedBox(height: 28),
                Panel(
                  padding: const EdgeInsets.all(20),
                  borderRadius: 20,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.info_outline_rounded,
                              size: 18, color: AppColors.primary),
                          const SizedBox(width: 8),
                          Text(
                            'LƯU Ý KHI KẾT NỐI',
                            style: GoogleFonts.plusJakartaSans(
                              fontWeight: FontWeight.w700,
                              fontSize: 12,
                              letterSpacing: 0.05 * 12,
                              color: AppColors.textDim,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '• Đưa điện thoại lại gần xe trong bán kính 2 mét\n'
                        '• Ghép đôi lần đầu: quẹt thẻ NFC mở khóa xe trước khi kết nối\n'
                        '• Kiểm tra không có thiết bị khác đang chiếm kết nối Bluetooth',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 13,
                          color: AppColors.textDim,
                          height: 1.6,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
