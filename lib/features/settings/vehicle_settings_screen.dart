// Vehicle Settings & Customization Screen — Cài Đặt & Tiện Ích Xe Dat Bike
// 1. Thông tin xe, phiên bản firmware thật, serial khung & snapshot VESC.
// 2. Đồng hồ taplo, khóa an toàn chống trộm, tự tắt khi đỗ, tên xe, thẻ NFC.
// 3. Còi tìm xe đơn khi xe đang tắt máy (findBikeBeep), tự động kết nối & cấu hình nâng cao (Custom Pairing Token FW 1.16+).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/ble/ble_controller.dart';
import '../../ui/app_theme.dart';
import '../../ui/widgets.dart';
import 'vehicle_management_screen.dart';

class VehicleSettingsScreen extends ConsumerStatefulWidget {
  const VehicleSettingsScreen({super.key});

  @override
  ConsumerState<VehicleSettingsScreen> createState() => _VehicleSettingsScreenState();
}

class _VehicleSettingsScreenState extends ConsumerState<VehicleSettingsScreen> {
  bool _isReadingSerial = false;
  bool _isSyncingTime = false;
  bool _isRefreshingDiagnostics = false;
  bool _isBeeping = false;
  late final TextEditingController _pairingTokenController;

  @override
  void initState() {
    super.initState();
    final initialToken = ref.read(bleProvider).pairingTokenOverride ??
        ref.read(bleProvider.notifier).pairingTokenOverride ??
        '';
    _pairingTokenController = TextEditingController(text: initialToken);
    // Mở screen khi đang kết nối → đọc giá trị settings THẬT từ xe
    // (đè cache local trong prefs — giá trị xe là chuẩn).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ble = ref.read(bleProvider);
      if (ble.phase == BlePhase.connected) {
        unawaited(ref.read(bleProvider.notifier).refreshFwSettings());
      }
    });
  }

  @override
  void dispose() {
    _pairingTokenController.dispose();
    super.dispose();
  }

  Future<void> _readSerial() async {
    setState(() => _isReadingSerial = true);
    final serial = await ref.read(bleProvider.notifier).readDeviceSerial();
    if (mounted) {
      setState(() => _isReadingSerial = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(serial != null ? '✅ Đã đọc số Serial xe: $serial' : 'Không thể đọc số Serial lúc này.'),
          backgroundColor: serial != null ? AppColors.tertiary : AppColors.amber,
        ),
      );
    }
  }

  Future<void> _refreshDiagnostics() async {
    setState(() => _isRefreshingDiagnostics = true);
    await ref.read(bleProvider.notifier).fetchVehicleDiagnostics();
    if (mounted) {
      setState(() => _isRefreshingDiagnostics = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('✅ Đã làm mới thông tin phần cứng & snapshot VESC'),
          backgroundColor: AppColors.tertiary,
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _syncTime() async {
    setState(() => _isSyncingTime = true);
    final res = await ref.read(bleProvider.notifier).syncTimeWithBike();
    if (mounted) {
      setState(() => _isSyncingTime = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(res),
          backgroundColor: res.contains('thành công') ? AppColors.tertiary : AppColors.amber,
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: Color(0xFF0F172A)),
          onPressed: () {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            }
          },
        ),
        centerTitle: true,
        title: Text(
          'Cài đặt xe',
          style: GoogleFonts.plusJakartaSans(
            fontWeight: FontWeight.w700,
            fontSize: 18,
            color: const Color(0xFF0F172A),
          ),
        ),

      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          // 1. Thông Tin Xe & Serial Khung
          _buildVehicleInfoCard(),
          const SizedBox(height: 16),

          // 2. Đồng Hồ Taplo & Thời Gian Thực
          const SectionTitle('ĐỒNG HỒ TAPLO'),
          const SizedBox(height: 10),
          _buildTimeSyncCard(),
          const SizedBox(height: 16),

          // 3. An toàn xe
          const SectionTitle('AN TOÀN XE'),
          const SizedBox(height: 10),
          _buildLockLightsCard(),
          const SizedBox(height: 16),

          // 4. Tiện ích & Tự động hóa ECU
          const SectionTitle('TIỆN ÍCH & TỰ ĐỘNG'),
          const SizedBox(height: 10),
          _buildUtilityCard(),
          const SizedBox(height: 16),

          // 5. Tự động kết nối & Quét xe
          const SectionTitle('KẾT NỐI & TỰ ĐỘNG QUÉT'),
          const SizedBox(height: 10),
          _buildAutoReconnectCard(),
          const SizedBox(height: 16),

          // 6. Còi tìm xe
          const SectionTitle('CÒI TÌM XE'),
          const SizedBox(height: 10),
          _buildFindBikeCard(),
          const SizedBox(height: 16),

          // 7. Nâng cao (lệnh nặng)
          _buildAdvancedSection(),
          const SizedBox(height: 16),

          // 8. Quản lý & Quên xe
          const SectionTitle('QUẢN LÝ XE'),
          const SizedBox(height: 10),
          _buildVehicleManagementCard(),
          const SizedBox(height: 40),
        ],
      ),
    );
  }

  void _showResult(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message, style: GoogleFonts.plusJakartaSans(fontSize: 12.5)),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 4),
      ));
  }

  // ========== THẺ 1: THÔNG TIN XE & SERIAL ==========
  Widget _buildVehicleInfoCard() {
    return Consumer(
      builder: (context, cardRef, _) {
        final info = cardRef.watch(
          bleProvider.select(
            (s) => (
              connected: s.phase == BlePhase.connected,
              firmwareVersion: s.firmwareVersion,
              telemetryVersion: s.lastTelemetry?.version,
              telemetryFrame: s.lastTelemetry?.frame,
              frameSerial: s.frameSerial,
              bikeName: s.bikeName,
              bikeModel: s.bikeModel,
              boardManifest: s.boardManifest,
              vescCurrent: s.vescCurrent,
              vescVoltage: s.vescVoltage,
              vescDutyCycle: s.vescDutyCycle,
            ),
          ),
        );
        final connected = info.connected;
        final fwRaw = (info.firmwareVersion != null &&
                info.firmwareVersion!.trim().isNotEmpty)
            ? info.firmwareVersion!.trim()
            : ((info.telemetryVersion != null &&
                    info.telemetryVersion!.trim().isNotEmpty)
                ? info.telemetryVersion!.trim()
                : null);
        final fwVersion = fwRaw ?? 'Chưa đồng bộ';
        final displaySerial = (info.frameSerial != null && info.frameSerial!.trim().isNotEmpty)
            ? info.frameSerial!.trim()
            : (info.telemetryFrame != null && info.telemetryFrame!.trim().isNotEmpty
                ? info.telemetryFrame!.trim()
                : null);

        return Panel(
      padding: const EdgeInsets.all(18),
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Image.asset(
                    'assets/images/bike_logo_3d.png',
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const Icon(Icons.two_wheeler_rounded, color: AppColors.primary, size: 28),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info.bikeName ?? 'Dat Bike EV',
                      style: GoogleFonts.spaceGrotesk(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    Text(
                      'Firmware: $fwVersion · ${connected ? "Đang kết nối" : "Chưa kết nối"}',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        color: connected ? AppColors.tertiary : AppColors.textDim,
                      ),
                    ),
                  ],
                ),
              ),
              StatusPill(
                label: connected ? 'ONLINE' : 'OFFLINE',
                color: connected ? AppColors.tertiary : AppColors.textDim,
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Divider(color: AppColors.panelBorder, height: 1),
          const SizedBox(height: 12),

          // KHUNG SỐ SERIAL KHUNG XE (FRAME / VIN) CHUYÊN DỤNG — Kinetic Stitch EV
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.panelSecondary,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.panelBorder, width: 1),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Icon(Icons.numbers_rounded, size: 14, color: AppColors.primary),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'SỐ SERIAL KHUNG XE (FRAME / VIN)',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.5,
                          color: AppColors.textDim,
                        ),
                      ),
                    ),
                    if (displaySerial != null)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: AppColors.tertiary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: AppColors.tertiary.withValues(alpha: 0.3),
                            width: 0.8,
                          ),
                        ),
                        child: Text(
                          'ĐÃ ĐỒNG BỘ',
                          style: GoogleFonts.spaceGrotesk(
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.5,
                            color: AppColors.tertiary,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        physics: const BouncingScrollPhysics(),
                        child: Text(
                          displaySerial ?? 'Chưa đọc từ firmware xe',
                          style: GoogleFonts.spaceGrotesk(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            letterSpacing: displaySerial != null ? 1.0 : 0.2,
                            color: displaySerial != null ? AppColors.textPrimary : AppColors.textDim,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (displaySerial != null)
                      IconButton(
                        tooltip: 'Sao chép số Serial',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        icon: const Icon(Icons.copy_rounded, size: 16, color: AppColors.textDim),
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: displaySerial));
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('✅ Đã sao chép số Serial: $displaySerial'),
                              duration: const Duration(seconds: 2),
                              backgroundColor: AppColors.panel,
                            ),
                          );
                        },
                      ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: connected && !_isReadingSerial ? _readSerial : null,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: connected ? AppColors.primary.withValues(alpha: 0.12) : AppColors.surface,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: connected ? AppColors.primary.withValues(alpha: 0.3) : AppColors.panelBorder,
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_isReadingSerial)
                              const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(strokeWidth: 1.8, color: AppColors.primary),
                              )
                            else
                              Icon(
                                Icons.refresh_rounded,
                                size: 14,
                                color: connected ? AppColors.primary : AppColors.textDim,
                              ),
                            const SizedBox(width: 4),
                            Text(
                              _isReadingSerial ? 'Đang đọc...' : 'Đọc lại',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: connected ? AppColors.primary : AppColors.textDim,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),

          // THẺ CHẨN ĐOÁN PHẦN CỨNG & SNAPSHOT VESC (Task 2.4)
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.panelSecondary,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.panelBorder, width: 1),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF8B5CF6).withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Icon(Icons.memory_rounded, size: 14, color: Color(0xFF8B5CF6)),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ĐỊNH DANH PHẦN CỨNG & SNAPSHOT VESC',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.5,
                          color: AppColors.textDim,
                        ),
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: connected && !_isRefreshingDiagnostics ? _refreshDiagnostics : null,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: connected ? const Color(0xFF8B5CF6).withValues(alpha: 0.12) : AppColors.surface,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: connected ? const Color(0xFF8B5CF6).withValues(alpha: 0.3) : AppColors.panelBorder,
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_isRefreshingDiagnostics)
                              const SizedBox(
                                width: 10,
                                height: 10,
                                child: CircularProgressIndicator(strokeWidth: 1.5, color: Color(0xFF8B5CF6)),
                              )
                            else
                              const Icon(Icons.refresh_rounded, size: 12, color: Color(0xFF8B5CF6)),
                            const SizedBox(width: 4),
                            Text(
                              _isRefreshingDiagnostics ? 'Đang đọc...' : 'Làm mới',
                              style: GoogleFonts.plusJakartaSans(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: connected ? const Color(0xFF8B5CF6) : AppColors.textDim,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                // Model & Manifest
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          'Model: ',
                          style: GoogleFonts.plusJakartaSans(fontSize: 11, color: AppColors.textDim),
                        ),
                        Expanded(
                          child: Text(
                            '${info.bikeModel.displayName} (${info.bikeModel.code})',
                            style: GoogleFonts.spaceGrotesk(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Text(
                          'Manifest: ',
                          style: GoogleFonts.plusJakartaSans(fontSize: 11, color: AppColors.textDim),
                        ),
                        Expanded(
                          child: Text(
                            info.boardManifest ?? '—',
                            style: GoogleFonts.spaceGrotesk(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppColors.textPrimary),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // VESC 3x float
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.panelBorder, width: 0.8),
                  ),
                  child: Row(
                    children: [
                      _vescMetric('Dòng VESC', '${(info.vescCurrent ?? 0.0).toStringAsFixed(2)} A'),
                      Container(width: 1, height: 20, color: AppColors.panelBorder),
                      _vescMetric('Điện Áp', '${(info.vescVoltage ?? 0.0).toStringAsFixed(1)} V'),
                      Container(width: 1, height: 20, color: AppColors.panelBorder),
                      _vescMetric('Duty Cycle', '${((info.vescDutyCycle ?? 0.0) * 100).toStringAsFixed(1)}%'),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
        );
      },
    );
  }

  Widget _vescMetric(String label, String value) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label, style: GoogleFonts.plusJakartaSans(fontSize: 9.5, color: AppColors.textDim)),
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(value, style: GoogleFonts.spaceGrotesk(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
          ),
        ],
      ),
    );
  }

  // ========== THẺ: ĐỒNG HỒ TAPLO & THỜI GIAN THỰC ==========
  Widget _buildTimeSyncCard() {
    return Consumer(
      builder: (context, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select((s) => (connected: s.phase == BlePhase.connected, lastSync: s.lastTimeSynced)),
        );
        final connected = data.connected;
        final lastSync = data.lastSync;
        final lastSyncStr = lastSync != null
            ? '${lastSync.hour.toString().padLeft(2, '0')}:${lastSync.minute.toString().padLeft(2, '0')}:${lastSync.second.toString().padLeft(2, '0')} (${lastSync.day}/${lastSync.month})'
            : 'Chưa đồng bộ phiên này';

        return Panel(
      padding: const EdgeInsets.all(18),
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(Icons.access_time_filled_rounded, color: AppColors.primary, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Đồng Hồ Màn Hình Taplo',
                      style: GoogleFonts.spaceGrotesk(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Lần cuối: $lastSyncStr',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        color: lastSync != null ? AppColors.tertiary : AppColors.textDim,
                        fontWeight: lastSync != null ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: connected ? AppColors.primary : AppColors.surface,
                  foregroundColor: connected ? Colors.white : AppColors.textDim,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                icon: _isSyncingTime
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.sync_rounded, size: 16),
                label: Text(
                  _isSyncingTime ? 'Đang gửi...' : 'Đồng bộ',
                  style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w700),
                ),
                onPressed: (connected && !_isSyncingTime) ? _syncTime : null,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Đồng bộ giờ điện thoại vào đồng hồ taplo của xe, khắc phục hiện tượng lệch giờ khi xe ngắt bình hoặc đỗ lâu ngày.',
            style: GoogleFonts.plusJakartaSans(fontSize: 11.5, color: AppColors.textDim, height: 1.4),
          ),
        ],
      ),
        );
      },
    );
  }



  // ========== THẺ 3: CÒI TÌM XE (SINGLE BEEP KHI XE ĐANG TẮT MÁY) ==========
  Widget _buildFindBikeCard() {
    return Consumer(
      builder: (context, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select(
            (s) => (
              connected: s.phase == BlePhase.connected,
              isBikeOn: s.lastTelemetry?.isBikeOn == true,
              isFindingBike: s.isFindingBike,
            ),
          ),
        );
        final connected = data.connected;
        return Panel(
          padding: const EdgeInsets.all(18),
          borderRadius: 20,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: AppColors.secondary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.campaign_rounded,
                        color: AppColors.secondary, size: 24),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Còi Tìm Xe (1 Tiếng Còi Đơn)',
                          style: GoogleFonts.spaceGrotesk(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          data.isBikeOn
                              ? 'Xe đang bật nguồn — còi tìm xe chỉ hoạt động khi xe TẮT máy'
                              : 'Phát 1 tiếng còi kèm nháy đèn hazard khi xe đang tắt máy',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 12,
                            color: data.isBikeOn
                                ? AppColors.amber
                                : AppColors.textDim,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: data.isFindingBike
                        ? AppColors.amber
                        : AppColors.secondary,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  icon: _isBeeping
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white),
                        )
                      : Icon(
                          data.isFindingBike
                              ? Icons.volume_off_rounded
                              : Icons.volume_up_rounded,
                          size: 20,
                        ),
                  label: Text(
                    data.isFindingBike
                        ? 'DỪNG CÒI TÌM XE'
                        : 'PHÁT 1 TIẾNG CÒI TÌM XE',
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.3,
                    ),
                  ),
                  onPressed: (connected && !_isBeeping)
                      ? () async {
                          setState(() => _isBeeping = true);
                          try {
                            final msg = data.isFindingBike
                                ? await ref
                                    .read(bleProvider.notifier)
                                    .stopFindBike()
                                : await ref
                                    .read(bleProvider.notifier)
                                    .findBikeBeep();
                            _showResult(msg);
                          } finally {
                            if (mounted) setState(() => _isBeeping = false);
                          }
                        }
                      : null,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Tiện ích xe & Tự động hóa ECU: Tự tắt khi đỗ + Đặt tên + Thẻ NFC.
  Widget _buildUtilityCard() {
    return Consumer(
      builder: (_, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select(
            (s) => (
              connected: s.phase == BlePhase.connected,
              idlingTurnOff: s.idlingTurnOff,
            ),
          ),
        );
        final connected = data.connected;
        return Panel(
      padding: const EdgeInsets.all(18),
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Cấu hình tiện ích & tự động hóa trực tiếp bởi ECU:',
                  style: GoogleFonts.plusJakartaSans(fontSize: 12.5, color: AppColors.textDim),
                ),
              ),
              if (connected)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Đọc giá trị thật từ xe',
                  icon: const Icon(Icons.sync_rounded, size: 18, color: AppColors.textDim),
                  onPressed: () async {
                    await ref.read(bleProvider.notifier).refreshFwSettings();
                    _showResult('Đã đồng bộ giá trị settings từ xe (xem log fw_settings_synced).');
                  },
                ),
            ],
          ),
          const SizedBox(height: 14),

          // 1. Tự tắt khi đỗ (69c79762)
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('TỰ TẮT KHI ĐỖ', style: GoogleFonts.spaceGrotesk(fontSize: 12, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text('Xe tự ngắt nguồn an toàn khi đỗ xe quá lâu không sử dụng',
                        style: GoogleFonts.plusJakartaSans(fontSize: 11, color: AppColors.textDim)),
                  ],
                ),
              ),
              Switch(
                value: data.idlingTurnOff,
                activeThumbColor: AppColors.primary,
                onChanged: connected ? (v) async {
                  ref.read(bleProvider.notifier).setIdlingTurnOff(v);
                  _showResult(await ref.read(bleProvider.notifier).setFwIdlingTurnOff(v));
                } : null,
              ),
            ],
          ),
          const Divider(color: AppColors.panelBorder, height: 24),

          // 3. Đặt tên xe — ghi THẬT xuống flash qua char 88c30d2c
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.primary,
                side: BorderSide(color: AppColors.primary.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.drive_file_rename_outline_rounded, size: 18),
              label: Text(
                'ĐỔI TÊN XE',
                style: GoogleFonts.spaceGrotesk(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0.3),
              ),
              onPressed: connected ? () async {
                final current = await ref.read(bleProvider.notifier).readFwBikeName();
                if (!mounted) return;
                final ctrl = TextEditingController(
                    text: current ?? ref.read(bleProvider).bikeName ?? '');
                final name = await showDialog<String>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: AppColors.panel,
                    title: Text('Đặt tên xe', style: GoogleFonts.spaceGrotesk(fontSize: 16)),
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextField(
                          controller: ctrl,
                          maxLength: 20,
                          autofocus: true,
                          decoration: const InputDecoration(
                            hintText: 'Vd: Dat Bike Quantum S1',
                            counterStyle: TextStyle(color: Colors.white54, fontSize: 11),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
'Tên xe hiển thị trên ứng dụng và Bluetooth (tối đa 20 ký tự).',
                          style: GoogleFonts.plusJakartaSans(fontSize: 11.5, color: AppColors.textDim),
                        ),
                      ],
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, null), child: const Text('Hủy')),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                        child: const Text('Lưu'),
                      ),
                    ],
                  ),
                );
                if (name != null && name.isNotEmpty) {
                  _showResult(await ref.read(bleProvider.notifier).setFwBikeName(name));
                }
              } : null,
            ),
          ),
          const SizedBox(height: 12),

          // 4. Thêm thẻ NFC mới (c75ebe03 — AUTH_SERVICE)
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.credit_card_rounded, size: 18),
              label: Text(
                'THÊM THẺ NFC MỚI',
                style: GoogleFonts.spaceGrotesk(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0.3),
              ),
              onPressed: connected ? () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: AppColors.panel,
                    title: Text('Thêm thẻ NFC mới?', style: GoogleFonts.spaceGrotesk(fontSize: 16)),
                    content: Text(
                      'Ứng dụng sẽ kích hoạt chế độ nhận thẻ → bạn quẹt THẺ MỚI vào đầu đọc trên xe trong vòng 10 giây để ghi nhận thẻ mở khóa.',
                      style: GoogleFonts.plusJakartaSans(fontSize: 12.5, height: 1.4),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
                      FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Bắt đầu')),
                    ],
                  ),
                );
                if (ok == true) {
                  _showResult(await ref.read(bleProvider.notifier).startAddNfcCard());
                }
              } : null,
            ),
          ),
        ],
      ),
        );
      },
    );
  }

  /// Khóa an toàn + Cổng cứu hộ b0ca953d — Cả hai đã verify trên xe thật (LAB).
  Widget _buildLockLightsCard() {
    return Consumer(
      builder: (context, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select(
            (s) => (
              connected: s.phase == BlePhase.connected,
              bikeModel: s.bikeModel,
              isLocked: s.isLocked,
              vescProgActive: s.vescProgActive,
            ),
          ),
        );
        final connected = data.connected;
        return Panel(
      padding: const EdgeInsets.all(18),
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Khóa an toàn (ARM qua eec8fd7f — LAB 23/10 xác minh)
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('KHÓA AN TOÀN (CHỐNG TRỘM)', style: GoogleFonts.spaceGrotesk(fontSize: 12, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(
                      !data.bikeModel.supportsImmobilizerLock
                          ? 'Dòng xe Weaver không trang bị rơ-le khóa chống trộm điện tử'
                          : (data.isLocked
                              ? 'Đang khóa: cần QUẸT THẺ NFC để mở · Còi hú khi đá chống'
                              : 'Xe phải TẮT mới khóa — app sẽ tự tắt xe. Sau khóa: quẹt thẻ NFC để mở, còi hú báo động khi xe bị động vào'),
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 11,
                        color: data.isLocked ? AppColors.error : AppColors.textDim,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: data.isLocked,
                activeThumbColor: AppColors.error,
                onChanged: (connected && data.bikeModel.supportsImmobilizerLock) ? (v) async {
                  if (v) {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        backgroundColor: AppColors.bg,
                        title: Text('Khóa an toàn xe?', style: GoogleFonts.spaceGrotesk(fontWeight: FontWeight.w700)),
                        content: Text(
                          'Quy trình khóa (chuẩn hóa):\n• Nếu xe đang BẬT → app TẮT xe trước\n• Xe KHÓA an toàn — KHÔNG kết nối/mở lại qua app cho đến khi QUẸT THẺ NFC\n• Còi sẽ HÚ khi có người động vào xe (đá chống)\n\nChắc chắn thẻ NFC của bạn đang trong tay?',
                          style: GoogleFonts.plusJakartaSans(fontSize: 13),
                        ),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('HỦY')),
                          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('KHÓA')),
                        ],
                      ),
                    );
                    if (ok != true) return;
                    _showResult(await ref.read(bleProvider.notifier).lockBike());
                  } else {
                    _showResult(await ref.read(bleProvider.notifier).unlockBike());
                  }
                } : null,
              ),
            ],
          ),
          // Chỉ hiển thị cảnh báo an toàn READ-ONLY nếu xe đang kẹt VESC DEV MODE (b0ca953d)
          if (data.vescProgActive) ...[
            const Divider(color: AppColors.panelBorder, height: 24),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.error.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.error.withValues(alpha: 0.4)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.warning_amber_rounded,
                      color: AppColors.error, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'CẢNH BÁO: VESC DEV MODE ĐANG BẬT',
                                style: GoogleFonts.spaceGrotesk(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.error,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            const StatusPill(
                              label: 'CHỈ ĐỌC',
                              color: AppColors.error,
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Chế độ nạp VESC (b0ca953d) đang kích hoạt và tạm ngừng giám sát động cơ / CAN watchdog. '
                          'Vui lòng dừng xe an toàn, tắt hẳn nguồn và bật lại xe (power-cycle) để thoát chế độ này.',
                          style: GoogleFonts.plusJakartaSans(
                            fontSize: 11.5,
                            color: AppColors.textPrimary,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
        );
      },
    );
  }

  /// NÂNG CAO & VẬN HÀNH THỬ NGHIỆM — Custom Pairing Token (FW 1.16+), Tắt BMS, Factory Reset BLE
  Widget _buildAdvancedSection() {
    return Consumer(
      builder: (context, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select(
            (s) => (
              connected: s.phase == BlePhase.connected,
              pairingTokenOverride: s.pairingTokenOverride,
            ),
          ),
        );
        final connected = data.connected;
        final activeOverride = data.pairingTokenOverride ??
            cardRef.read(bleProvider.notifier).pairingTokenOverride;
        final hasOverride =
            activeOverride != null && activeOverride.trim().isNotEmpty;

        return Container(
      decoration: BoxDecoration(
        color: AppColors.bg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.textDim.withValues(alpha: 0.3)),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: Material(
          color: Colors.transparent,
          child: ExpansionTile(
            tilePadding: const EdgeInsets.symmetric(horizontal: 14),
            childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
            iconColor: AppColors.textDim,
            title: Text(
              'NÂNG CAO & VẬN HÀNH THỬ NGHIỆM',
              style: GoogleFonts.spaceGrotesk(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.textDim),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                'Custom Pairing Token (FW 1.16+) · Tắt BMS · Reset BLE',
                style: GoogleFonts.plusJakartaSans(fontSize: 10.5, color: AppColors.textDim),
              ),
            ),
            children: [
              // Custom Pairing Token (FW 1.16+) — khả dụng kể cả khi chưa kết nối
              _buildPairingTokenOverrideCard(hasOverride: hasOverride),
              const SizedBox(height: 12),

              Container(
                padding: const EdgeInsets.all(10),
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: AppColors.amber.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.amber.withValues(alpha: 0.25)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.warning_amber_rounded, size: 16, color: AppColors.amber),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Các lệnh dưới đây can thiệp sâu vào nguồn pin và cài đặt Bluetooth trên xe. Người dùng cần cân nhắc rủi ro trước khi thực hiện.',
                        style: GoogleFonts.plusJakartaSans(fontSize: 11, color: AppColors.textDim, height: 1.35),
                      ),
                    ),
                  ],
                ),
              ),

              // Tắt BMS + Factory reset
              _buildAdvancedCard(connected),
            ],
          ),
        ),
      ),
        );
      },
    );
  }

  /// Custom Pairing Token (FW 1.16+) — hỗ trợ tương thích firmware mới không cần sửa code.
  Widget _buildPairingTokenOverrideCard({required bool hasOverride}) {
    return Panel(
      padding: const EdgeInsets.all(16),
      borderRadius: 16,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Custom Pairing Token (FW 1.16+)',
                  style: GoogleFonts.spaceGrotesk(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              StatusPill(
                label: hasOverride ? 'TÙY CHỈNH' : 'MẶC ĐỊNH',
                color: hasOverride ? AppColors.primary : AppColors.textDim,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Ứng dụng đã tích hợp sẵn token cho FW 1.14.0, 1.14.1 và 1.15.0. '
            'Chỉ nhập UUID tùy chỉnh bên dưới nếu xe dùng firmware mới hơn (1.16+).',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 11.5,
              color: AppColors.textDim,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _pairingTokenController,
            style: GoogleFonts.spaceGrotesk(
              fontSize: 12.5,
              color: AppColors.textPrimary,
            ),
            decoration: InputDecoration(
              hintText: 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx',
              hintStyle: GoogleFonts.spaceGrotesk(
                fontSize: 12,
                color: AppColors.textMuted,
              ),
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              filled: true,
              fillColor: AppColors.panelSecondary,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: AppColors.panelBorder),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: AppColors.panelBorder),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () async {
                    _pairingTokenController.clear();
                    await ref
                        .read(bleProvider.notifier)
                        .setPairingTokenOverride(null);
                    _showResult('Đã xóa Custom Pairing Token (dùng mặc định theo FW).');
                  },
                  child: Text(
                    'DÙNG MẶC ĐỊNH',
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () async {
                    final raw = _pairingTokenController.text.trim();
                    await ref
                        .read(bleProvider.notifier)
                        .setPairingTokenOverride(raw.isEmpty ? null : raw);
                    _showResult(
                      raw.isEmpty
                          ? 'Đã xóa Custom Pairing Token (dùng mặc định theo FW).'
                          : 'Đã lưu Custom Pairing Token cho phiên kết nối kế tiếp.',
                    );
                  },
                  child: Text(
                    'LƯU TOKEN',
                    style: GoogleFonts.spaceGrotesk(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Nâng cao: Tắt BMS + Factory reset BLE.
  Widget _buildAdvancedCard(bool connected) {
    return Panel(
      padding: const EdgeInsets.all(18),
      borderRadius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Các lệnh nặng — chỉ dùng khi hiểu rõ hậu quả:',
            style: GoogleFonts.plusJakartaSans(fontSize: 12.5, color: AppColors.textDim),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.amber,
                side: BorderSide(color: AppColors.amber.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.battery_alert_rounded, size: 18),
              label: Text(
                'TẮT HẲN BMS (ĐỖ LÂU)',
                style: GoogleFonts.spaceGrotesk(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0.3),
              ),
              onPressed: connected ? () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: AppColors.panel,
                    title: Text('Tắt hẳn BMS?', style: GoogleFonts.spaceGrotesk(fontSize: 16)),
                    content: Text(
                      'Pin sẽ ngắt hoàn toàn — xe KHÔNG phản hồi Bluetooth cho đến khi bạn bật lại nguồn xe vật lý. Chỉ dùng khi đỗ lâu ngày để bảo toàn pin.',
                      style: GoogleFonts.plusJakartaSans(fontSize: 12.5, height: 1.4),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
                      FilledButton(
                        style: FilledButton.styleFrom(backgroundColor: AppColors.error),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Tắt BMS'),
                      ),
                    ],
                  ),
                );
                if (ok == true) {
                  _showResult(await ref.read(bleProvider.notifier).turnOffBms());
                }
              } : null,
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.error,
                side: BorderSide(color: AppColors.error.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.restart_alt_rounded, size: 18),
              label: Text(
                'FACTORY RESET CÀI ĐẶT BLE',
                style: GoogleFonts.spaceGrotesk(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0.3),
              ),
              onPressed: connected ? () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: AppColors.panel,
                    title: Text('Factory reset BLE?', style: GoogleFonts.spaceGrotesk(fontSize: 16)),
                    content: Text(
                      'Xóa toàn bộ cài đặt Bluetooth của xe (bond, password, thẻ…? — theo firmware "Factory reset BLE settings"). Sau reset có thể phải ghép lại từ đầu. KHÔNG hoàn tác được.',
                      style: GoogleFonts.plusJakartaSans(fontSize: 12.5, height: 1.4),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
                      FilledButton(
                        style: FilledButton.styleFrom(backgroundColor: AppColors.error),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Reset'),
                      ),
                    ],
                  ),
                );
                if (ok == true) {
                  _showResult(await ref.read(bleProvider.notifier).factoryResetBle());
                }
              } : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAutoReconnectCard() {
    return Consumer(
      builder: (context, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select(
            (s) => (
              autoReconnect: s.autoReconnect,
              continuousScan: s.continuousScan,
              reconnectMaxAttempts: s.reconnectMaxAttempts,
              reconnectIntervalSeconds: s.reconnectIntervalSeconds,
            ),
          ),
        );
        return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.panel,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.panelBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Tự động quét & kết nối lại',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Tự tìm và kết nối xe khi mở app hoặc mất tín hiệu',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 11.5,
                        color: AppColors.textDim,
                      ),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(
                value: data.autoReconnect,
                activeTrackColor: AppColors.primary,
                onChanged: (v) {
                  ref.read(bleProvider.notifier).setAutoReconnect(v);
                  _showResult(v ? 'Đã bật tự động kết nối lại' : 'Đã tắt tự động quét');
                },
              ),
            ],
          ),
          if (data.autoReconnect) ...[
            const SizedBox(height: 12),
            const Divider(color: AppColors.panelBorder, height: 1),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Quét liên tục (Không giới hạn)',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Liên tục tìm kiếm và kết nối lại ngay khi xe xuất hiện',
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 11,
                          color: AppColors.textDim,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch.adaptive(
                  value: data.continuousScan,
                  activeTrackColor: AppColors.tertiary,
                  onChanged: (v) {
                    ref.read(bleProvider.notifier).setContinuousScan(v);
                    _showResult(v ? 'Đã bật chế độ quét liên tục' : 'Đã chuyển về giới hạn số lần quét');
                  },
                ),
              ],
            ),
            if (!data.continuousScan) ...[
              const SizedBox(height: 12),
              Text(
                'Số lần thử kết nối lại tối đa:',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textDim,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  _buildSegmentOption(
                    label: '3 lần',
                    desc: 'Nhanh',
                    isSelected: data.reconnectMaxAttempts == 3,
                    onTap: () {
                      ref.read(bleProvider.notifier).setReconnectMaxAttempts(3);
                      _showResult('Số lần quét tối đa: 3 lần');
                    },
                  ),
                  const SizedBox(width: 8),
                  _buildSegmentOption(
                    label: '5 lần',
                    desc: 'Chuẩn',
                    isSelected: data.reconnectMaxAttempts == 5,
                    onTap: () {
                      ref.read(bleProvider.notifier).setReconnectMaxAttempts(5);
                      _showResult('Số lần quét tối đa: 5 lần');
                    },
                  ),
                  const SizedBox(width: 8),
                  _buildSegmentOption(
                    label: '10 lần',
                    desc: 'Kiên trì',
                    isSelected: data.reconnectMaxAttempts == 10,
                    onTap: () {
                      ref.read(bleProvider.notifier).setReconnectMaxAttempts(10);
                      _showResult('Số lần quét tối đa: 10 lần');
                    },
                  ),
                  const SizedBox(width: 8),
                  _buildSegmentOption(
                    label: '15 lần',
                    desc: 'Nhiều',
                    isSelected: data.reconnectMaxAttempts == 15,
                    onTap: () {
                      ref.read(bleProvider.notifier).setReconnectMaxAttempts(15);
                      _showResult('Số lần quét tối đa: 15 lần');
                    },
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Text(
              'Chu kỳ quét / Giãn cách giữa các lần thử:',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppColors.textDim,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                _buildSegmentOption(
                  label: '3s',
                  desc: 'Rất nhanh',
                  isSelected: data.reconnectIntervalSeconds == 3,
                  onTap: () {
                    ref.read(bleProvider.notifier).setReconnectIntervalSeconds(3);
                    _showResult('Chu kỳ quét: 3 giây');
                  },
                ),
                const SizedBox(width: 8),
                _buildSegmentOption(
                  label: '5s',
                  desc: 'Tiêu chuẩn',
                  isSelected: data.reconnectIntervalSeconds == 5,
                  onTap: () {
                    ref.read(bleProvider.notifier).setReconnectIntervalSeconds(5);
                    _showResult('Chu kỳ quét: 5 giây');
                  },
                ),
                const SizedBox(width: 8),
                _buildSegmentOption(
                  label: '10s',
                  desc: 'Cân bằng',
                  isSelected: data.reconnectIntervalSeconds == 10,
                  onTap: () {
                    ref.read(bleProvider.notifier).setReconnectIntervalSeconds(10);
                    _showResult('Chu kỳ quét: 10 giây');
                  },
                ),
                const SizedBox(width: 8),
                _buildSegmentOption(
                  label: '20s',
                  desc: 'Tiết kiệm',
                  isSelected: data.reconnectIntervalSeconds == 20,
                  onTap: () {
                    ref.read(bleProvider.notifier).setReconnectIntervalSeconds(20);
                    _showResult('Chu kỳ quét: 20 giây');
                  },
                ),
              ],
            ),
          ],
        ],
      ),
        );
      },
    );
  }

  Widget _buildSegmentOption({
    required String label,
    required String desc,
    required bool isSelected,
    VoidCallback? onTap,
  }) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isSelected ? AppColors.primary : AppColors.panelSecondary,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isSelected ? AppColors.primary : AppColors.panelBorder,
              width: 1,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: GoogleFonts.spaceGrotesk(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: isSelected ? Colors.white : AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                desc,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 9.5,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                  color: isSelected ? Colors.white.withValues(alpha: 0.85) : AppColors.textDim,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVehicleManagementCard() {
    return Consumer(
      builder: (context, cardRef, _) {
        final data = cardRef.watch(
          bleProvider.select((s) => (savedCount: s.savedBikes.length, bikeName: s.bikeName)),
        );
        return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.panel,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.panelBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.primary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(Icons.garage_rounded, color: AppColors.primary, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Nhà xe (${data.savedCount} xe)',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Quản lý & chuyển đổi xe',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 11.5,
                        color: AppColors.textDim,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primary.withValues(alpha: 0.12),
                  foregroundColor: AppColors.primary,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const VehicleManagementScreen()),
                  );
                },
                child: Text(
                  'VÀO NHÀ XE',
                  style: GoogleFonts.spaceGrotesk(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const Divider(color: AppColors.panelBorder, height: 24),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.error,
                side: BorderSide(color: AppColors.error.withValues(alpha: 0.4)),
                padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.delete_forever_rounded, size: 18),
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  'QUÊN XE ĐÃ KẾT NỐI',
                  style: GoogleFonts.spaceGrotesk(fontSize: 12.5, fontWeight: FontWeight.w700, letterSpacing: 0.3),
                ),
              ),
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: AppColors.panel,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                    title: Text(
                      'Quên xe đã kết nối?',
                      style: GoogleFonts.spaceGrotesk(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.error),
                    ),
                    content: Text(
                      'Hành động này sẽ ngắt kết nối và xóa thông tin xe "${data.bikeName ?? "hiện tại"}" khỏi ứng dụng.\n\nTrên iOS: Hãy vào Cài đặt > Bluetooth > chọn biểu tượng (i) cạnh tên xe > Quên thiết bị này để hủy ghép đôi hệ thống hoàn toàn.',
                      style: GoogleFonts.plusJakartaSans(fontSize: 12.5, height: 1.4),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Hủy')),
                      FilledButton(
                        style: FilledButton.styleFrom(backgroundColor: AppColors.error),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Xóa / Quên'),
                      ),
                    ],
                  ),
                );
                if (ok == true && mounted) {
                  await ref.read(bleProvider.notifier).forgetBike();
                  _showResult('Đã xóa thông tin xe đã kết nối');
                }
              },
            ),
          ),
        ],
      ),
        );
      },
    );
  }
}
