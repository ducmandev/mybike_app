// Bác Sĩ Pin & Chẩn Đoán Lỗi OBD — Động cơ phân tích chuyên sâu cho xe Dat Bike.
//
// 1. Phân tích cell pin thực tế (20S NMC / 23S LFP): Vmax, Vmin, Vavg, Delta V (mV).
// 2. Bản đồ nhiệt độ 3 điểm: Motor, Inverter/ECU, Battery Pack/BMS.
// 3. Hệ thống mã lỗi OBD: Giải mã bitmask Dashboard [33..36] đã xác minh từ binary firmware
//    qua `decodeBikeErrorMask(telemetry.error)` kết hợp bảo vệ pack/cell từ BMS (`84c7be0b`).

import 'dart:math';
import '../models/bike_model_profile.dart';
import '../proto/bike_log.dart';

enum CellBalanceGrade {
  unknown('Chờ telemetry BMS', 'Chưa nhận được gói tin chi tiết điện áp từng cell từ BMS xe.'),
  excellent('Hoàn hảo', 'Độ lệch áp cực thấp, các cell đồng đều tuyệt đối.'),
  good('Tốt', 'Khối pin cân bằng tốt, hiệu suất xả nạp tối ưu.'),
  fair('Cần theo dõi', 'Có độ lệch áp nhẹ giữa các cell, nên sạc đầy để BMS cân bằng.'),
  poor('Lệch áp cao', 'Các cell lệch áp đáng kể (>80mV), cần cắm sạc qua đêm.'),
  critical('BÁO ĐỘNG', 'Nguy cơ tụt áp cell nghiêm trọng (>120mV), hạn chế vặn ga mạnh!');

  final String label;
  final String description;
  const CellBalanceGrade(this.label, this.description);
}

enum ThermalStatus {
  cool('Mát', 0xFF10B981),
  normal('Bình thường', 0xFF0EA5E9),
  warm('Ấm', 0xFFF59E0B),
  hot('Nóng', 0xFFF97316),
  critical('Nguy hiểm', 0xFFEF4444);

  final String label;
  final int colorValue;
  const ThermalStatus(this.label, this.colorValue);
}

class ThermalZone {
  final String name;
  final double temperature;
  final double warningTemp;
  final double criticalTemp;
  final ThermalStatus status;

  const ThermalZone({
    required this.name,
    required this.temperature,
    required this.warningTemp,
    required this.criticalTemp,
    required this.status,
  });

  factory ThermalZone.evaluate({
    required String name,
    required double temp,
    required double warningTemp,
    required double criticalTemp,
  }) {
    final ThermalStatus status;
    if (temp <= 0) {
      status = ThermalStatus.cool;
    } else if (temp <= 35) {
      status = ThermalStatus.cool;
    } else if (temp < warningTemp - 10) {
      status = ThermalStatus.normal;
    } else if (temp < warningTemp) {
      status = ThermalStatus.warm;
    } else if (temp < criticalTemp) {
      status = ThermalStatus.hot;
    } else {
      status = ThermalStatus.critical;
    }

    return ThermalZone(
      name: name,
      temperature: temp,
      warningTemp: warningTemp,
      criticalTemp: criticalTemp,
      status: status,
    );
  }
}

class ObdDiagnosticItem {
  final int id;
  final String name;
  final String code;
  final bool isHealthy;
  final String severity; // 'Tốt', 'Cảnh báo', 'Khẩn cấp'
  final String description;
  final String recommendation;

  const ObdDiagnosticItem({
    required this.id,
    required this.name,
    required this.code,
    required this.isHealthy,
    required this.severity,
    required this.description,
    required this.recommendation,
  });
}

class BatteryHealthReport {
  final List<double> cellVoltages;
  final int cellCount;
  final double maxCellVoltage;
  final int maxCellIndex;
  final double minCellVoltage;
  final int minCellIndex;
  final double avgCellVoltage;
  final double deltaVoltageMv;
  final CellBalanceGrade balanceGrade;
  final int healthPercentage; // SOH 0-100%
  final double packVoltage;
  final double currentAmp;
  final bool isBalancing;
  final int chargeCycles;
  final double internalResistanceMo; // mOhm
  final ThermalZone motorThermal;
  final ThermalZone ecuThermal;
  final ThermalZone bmsThermal;
  final List<ObdDiagnosticItem> obdItems;
  final int safetyScore; // 0-100
  final bool hasLiveTelemetry;
  final bool isSimulated;
  final String packConfigName;
  final int rawErrorCode;
  final List<BikeErrorBit> decodedErrors;

  const BatteryHealthReport({
    required this.cellVoltages,
    required this.cellCount,
    required this.maxCellVoltage,
    required this.maxCellIndex,
    required this.minCellVoltage,
    required this.minCellIndex,
    required this.avgCellVoltage,
    required this.deltaVoltageMv,
    required this.balanceGrade,
    required this.healthPercentage,
    required this.packVoltage,
    required this.currentAmp,
    required this.isBalancing,
    required this.chargeCycles,
    required this.internalResistanceMo,
    required this.motorThermal,
    required this.ecuThermal,
    required this.bmsThermal,
    required this.obdItems,
    required this.safetyScore,
    this.hasLiveTelemetry = false,
    this.isSimulated = false,
    this.packConfigName = 'Đang chờ BMS...',
    this.rawErrorCode = 0,
    this.decodedErrors = const [],
  });
}

class BatteryDiagnosticsService {
  BatteryDiagnosticsService._();

  static BatteryHealthReport analyze({
    BikeLogMsg? telemetry,
    BatteryLogMsg? battery,
    String? modelName,
    BikeModel? bikeModel,
  }) {
    final bool hasLiveTelemetry = (telemetry != null && telemetry.voltage > 0) || battery != null;
    final packVoltage = battery?.voltage ?? telemetry?.voltage ?? 0.0;
    final currentAmp = battery?.current ?? telemetry?.phase ?? 0.0;

    List<double> cells = [];
    bool isSimulated = false;
    final String packConfig;

    if (battery != null && battery.cellVols.isNotEmpty) {
      // 1. DỮ LIỆU THỰC TẾ TỪ BLUETOOTH BMS (Single Source of Truth)
      // Pack Dat Bike thực tế là 20S NMC hoặc 23S LFP (không bao giờ 24-cell).
      cells = List<double>.from(battery.cellVols);
      isSimulated = false;
      packConfig = '${cells.length}S (${cells.length} Cell)';
    } else {
      // 2. Khi offline hoặc xe chưa truyền bản tin BMS:
      // Không bịa số cell, không sinh dữ liệu giả.
      cells = const [];
      isSimulated = true;
      packConfig = bikeModel != null
          ? '${bikeModel.packTopologyLabel} (Chờ BMS...)'
          : 'Đang chờ BMS...';
    }

    final double vMax;
    final int maxIdx;
    final double vMin;
    final int minIdx;
    final double avgV;
    final double deltaMv;
    final CellBalanceGrade grade;

    if (cells.isNotEmpty) {
      double maxVal = cells.first;
      int mIdx = 1;
      double minVal = cells.first;
      int nIdx = 1;
      double sum = 0.0;

      for (int i = 0; i < cells.length; i++) {
        final v = cells[i];
        sum += v;
        if (v > maxVal) {
          maxVal = v;
          mIdx = i + 1;
        }
        if (v < minVal) {
          minVal = v;
          nIdx = i + 1;
        }
      }
      vMax = maxVal;
      maxIdx = mIdx;
      vMin = minVal;
      minIdx = nIdx;
      avgV = sum / cells.length;
      deltaMv = (vMax - vMin) * 1000.0;

      if (deltaMv <= 20.0) {
        grade = CellBalanceGrade.excellent;
      } else if (deltaMv <= 45.0) {
        grade = CellBalanceGrade.good;
      } else if (deltaMv <= 80.0) {
        grade = CellBalanceGrade.fair;
      } else if (deltaMv <= 120.0) {
        grade = CellBalanceGrade.poor;
      } else {
        grade = CellBalanceGrade.critical;
      }
    } else {
      vMax = 0.0;
      maxIdx = 0;
      vMin = 0.0;
      minIdx = 0;
      avgV = 0.0;
      deltaMv = 0.0;
      grade = CellBalanceGrade.unknown;
    }

    // Ước lượng SOH (State of Health)
    final cycles = battery?.socCycles.round() ?? (telemetry != null ? (telemetry.odo / 150.0).round() : 0);
    int health = hasLiveTelemetry ? (100 - (cycles * 0.03).round()) : 100;
    if (hasLiveTelemetry) {
      if (deltaMv > 80) health -= 5;
      if (deltaMv > 120) health -= 10;
      health = health.clamp(60, 100);
    }

    // Bản đồ nhiệt 3 điểm: Khi offline trả về 0.0, không bịa nhiệt độ
    final motorZone = ThermalZone.evaluate(
      name: 'Động cơ (Motor)',
      temp: telemetry?.motor ?? (hasLiveTelemetry ? 32.0 : 0.0),
      warningTemp: 75.0,
      criticalTemp: 90.0,
    );

    final ecuZone = ThermalZone.evaluate(
      name: 'Biến tần (ECU)',
      temp: telemetry?.ecu ?? (hasLiveTelemetry ? 30.0 : 0.0),
      warningTemp: 65.0,
      criticalTemp: 80.0,
    );

    final bmsZone = ThermalZone.evaluate(
      name: 'Khối Pin (BMS)',
      temp: telemetry?.bmsTemp ?? (battery?.ntcs.isNotEmpty == true ? battery!.ntcs.first : (hasLiveTelemetry ? 29.0 : 0.0)),
      warningTemp: 48.0,
      criticalTemp: 58.0,
    );

    // Quét & Giải mã bitmask lỗi Dashboard [33..36] đã xác minh từ binary + BMS 84c7be0b
    final errorCode = telemetry?.error ?? 0;
    final decodedErrors = hasLiveTelemetry ? decodeBikeErrorMask(errorCode) : const <BikeErrorBit>[];
    final obdItems = _evaluateObdSystems(
      errorCode,
      decodedErrors,
      telemetry,
      battery,
      packVoltage,
      bikeModel,
      hasLiveTelemetry,
    );

    // Điểm an toàn vận hành
    final activeErrors = obdItems.where((item) => !item.isHealthy).length;
    final safetyScore = hasLiveTelemetry ? max(0, 100 - (activeErrors * 25)) : 0;

    return BatteryHealthReport(
      cellVoltages: cells,
      cellCount: cells.length,
      maxCellVoltage: vMax,
      maxCellIndex: maxIdx,
      minCellVoltage: vMin,
      minCellIndex: minIdx,
      avgCellVoltage: avgV,
      deltaVoltageMv: deltaMv,
      balanceGrade: grade,
      healthPercentage: health,
      packVoltage: packVoltage,
      currentAmp: currentAmp,
      isBalancing: (battery?.balancing ?? 0) != 0,
      chargeCycles: cycles,
      internalResistanceMo: battery?.resistor ?? (hasLiveTelemetry ? 18.5 : 0.0),
      motorThermal: motorZone,
      ecuThermal: ecuZone,
      bmsThermal: bmsZone,
      obdItems: obdItems,
      safetyScore: safetyScore,
      hasLiveTelemetry: hasLiveTelemetry,
      isSimulated: isSimulated,
      packConfigName: packConfig,
      rawErrorCode: errorCode,
      decodedErrors: decodedErrors,
    );
  }

  /// Giải mã bitmask lỗi Dashboard [33..36] (binary-verified vcu/mainPcb 1.15.0)
  /// kết hợp bảo vệ pack/cell từ `BatteryLogMsg` (`84c7be0b`) và giám sát nhiệt độ.
  static List<ObdDiagnosticItem> _evaluateObdSystems(
    int errorCode,
    List<BikeErrorBit> decodedErrors,
    BikeLogMsg? telemetry,
    BatteryLogMsg? battery,
    double packVoltage,
    BikeModel? bikeModel,
    bool hasLiveTelemetry,
  ) {
    if (!hasLiveTelemetry) {
      return const [
        ObdDiagnosticItem(
          id: 1,
          name: 'Chênh Lệch Điện Áp ECU – BMS',
          code: 'ERR-001',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để kiểm tra chênh lệch áp bus nguồn (bit 0).',
        ),
        ObdDiagnosticItem(
          id: 2,
          name: 'Toàn Vẹn Firmware LCD / FrontPCB',
          code: 'ERR-004',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để kiểm tra mã băm LCD/FrontPCB (bit 2).',
        ),
        ObdDiagnosticItem(
          id: 3,
          name: 'Cảm Biến Tay Ga / Ngõ Vào Quá Áp',
          code: 'ERR-008',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để kiểm tra tín hiệu cảm biến tay ga (bit 3).',
        ),
        ObdDiagnosticItem(
          id: 4,
          name: 'Bộ Nhớ Hệ Thống ECU (Free Heap)',
          code: 'ERR-016',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để giám sát tài nguyên RAM ECU (bit 4).',
        ),
        ObdDiagnosticItem(
          id: 5,
          name: 'Tương Thích Cấu Hình Pack Pin BMS',
          code: 'ERR-032',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để kiểm tra cấu hình BMS so với model xe (bit 5).',
        ),
        ObdDiagnosticItem(
          id: 6,
          name: 'Tương Thích Bộ Điều Tốc (Controller/PCU)',
          code: 'ERR-064',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để kiểm tra mã phần cứng bộ điều tốc (bit 6).',
        ),
        ObdDiagnosticItem(
          id: 7,
          name: 'Trạng Thái Khóa Dịch Vụ Đội Xe',
          code: 'ERR-128',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để kiểm tra trạng thái khóa đội xe (bit 7).',
        ),
        ObdDiagnosticItem(
          id: 8,
          name: 'Bảo Vệ Pack & Cell Pin (BMS)',
          code: 'BMS-PROT',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ gói tin BMS (84c7be0b).',
          recommendation: 'Kết nối Bluetooth với xe để đọc cờ bảo vệ cell/pack từ BMS.',
        ),
        ObdDiagnosticItem(
          id: 9,
          name: 'Nhiệt Độ Khối Pin (BMS NTC)',
          code: 'BMS-TEMP-NTC',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để giám sát cảm biến nhiệt cell pin.',
        ),
        ObdDiagnosticItem(
          id: 10,
          name: 'Nhiệt Độ ECU & Động Cơ',
          code: 'THERM-SYS',
          isHealthy: true,
          severity: 'Chờ kết nối',
          description: 'Chưa kết nối xe — Đang chờ dữ liệu Telemetry.',
          recommendation: 'Kết nối Bluetooth với xe để giám sát nhiệt độ biến tần và động cơ.',
        ),
      ];
    }

    final bitMap = <int, BikeErrorBit>{
      for (final b in decodedErrors) b.bit: b,
    };

    final bit0 = bitMap[0];
    final bit2 = bitMap[2];
    final bit3 = bitMap[3];
    final bit4 = bitMap[4];
    final bit5 = bitMap[5];
    final bit6 = bitMap[6];
    final bit7 = bitMap[7];

    final cutoffV = bikeModel?.cutoffVoltage ?? 60.0;
    final hasBmsProtFlag = battery != null &&
        (battery.protection != 0 ||
            battery.error != 0 ||
            battery.protections.any((p) => p != 0));
    final isUnderVoltage = packVoltage > 0.0 && packVoltage < cutoffV;
    final isBmsProtFault = hasBmsProtFlag || isUnderVoltage;

    final maxNtc = (battery != null && battery.ntcs.isNotEmpty)
        ? battery.ntcs.reduce(max)
        : (telemetry?.bmsTemp ?? 0.0);
    final isBmsOverTemp = maxNtc > 55.0;

    final ecuTemp = telemetry?.ecu ?? 0.0;
    final motorTemp = telemetry?.motor ?? 0.0;
    final isThermalFault = ecuTemp > 75.0 || motorTemp > 85.0;

    final items = <ObdDiagnosticItem>[
      ObdDiagnosticItem(
        id: 1,
        name: bit0?.title ?? 'Chênh Lệch Điện Áp ECU – BMS',
        code: bit0 != null ? 'ERR-${bit0.code}' : 'ERR-001',
        isHealthy: bit0 == null,
        severity: bit0 == null ? 'Tốt' : (bit0.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit0?.detail ??
            'Điện áp bus nguồn giữa bộ điều tốc và BMS đồng bộ bình thường (${packVoltage.toStringAsFixed(1)}V).',
        recommendation: bit0 != null
            ? 'Tắt nguồn xe và kiểm tra giắc nguồn chính, mạch precharge hoặc contactor pin tại trung tâm dịch vụ.'
            : 'Mạch bus điện áp cao hoạt động ổn định.',
      ),
      ObdDiagnosticItem(
        id: 2,
        name: bit2?.title ?? 'Toàn Vẹn Firmware LCD / FrontPCB',
        code: bit2 != null ? 'ERR-${bit2.code}' : 'ERR-004',
        isHealthy: bit2 == null,
        severity: bit2 == null ? 'Tốt' : (bit2.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit2?.detail ??
            'Mã băm firmware bảng mạch hiển thị khớp chuẩn hệ thống.',
        recommendation: bit2 != null
            ? 'Không thể bật xe do sai khớp firmware LCD/FrontPCB. Liên hệ Dat Bike Store để đồng bộ firmware.'
            : 'Giao tiếp và firmware bảng hiển thị hợp lệ.',
      ),
      ObdDiagnosticItem(
        id: 3,
        name: bit3?.title ?? 'Cảm Biến Tay Ga / Ngõ Vào Quá Áp',
        code: bit3 != null ? 'ERR-${bit3.code}' : 'ERR-008',
        isHealthy: bit3 == null,
        severity: bit3 == null ? 'Tốt' : (bit3.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit3?.detail ??
            'Tín hiệu điện áp cảm biến tay ga nằm trong dải an toàn (< 3.0V).',
        recommendation: bit3 != null
            ? 'Nhả hoàn toàn tay ga và khởi động lại xe. Nếu lỗi lặp lại, kiểm tra cụm cảm biến Hall tay ga và dây dẫn.'
            : 'Cảm biến tay ga phản hồi tuyến tính, ổn định.',
      ),
      ObdDiagnosticItem(
        id: 4,
        name: bit4?.title ?? 'Bộ Nhớ Hệ Thống ECU (Free Heap)',
        code: bit4 != null ? 'ERR-${bit4.code}' : 'ERR-016',
        isHealthy: bit4 == null,
        severity: bit4 == null ? 'Tốt' : (bit4.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit4?.detail ??
            'Bộ nhớ RAM khả dụng trên bộ điều khiển trung tâm ở mức an toàn (>= 5000 B).',
        recommendation: bit4 != null
            ? 'Tắt nguồn xe hoàn toàn và khởi động lại để giải phóng bộ nhớ ECU.'
            : 'Tài nguyên hệ thống vận hành mượt mà.',
      ),
      ObdDiagnosticItem(
        id: 5,
        name: bit5?.title ?? 'Tương Thích Cấu Hình Pack Pin BMS',
        code: bit5 != null ? 'ERR-${bit5.code}' : 'ERR-032',
        isHealthy: bit5 == null,
        severity: bit5 == null ? 'Tốt' : (bit5.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit5?.detail ??
            'Hồ sơ cấu hình pack pin BMS khớp hoàn toàn với model xe hiện tại.',
        recommendation: bit5 != null
            ? 'Cấu hình pack pin không khớp với dòng xe (NMC 20S / LFP 23S). Liên hệ kỹ thuật viên Dat Bike kiểm tra BMS.'
            : 'Cấu hình BMS và model xe tương thích.',
      ),
      ObdDiagnosticItem(
        id: 6,
        name: bit6?.title ?? 'Tương Thích Bộ Điều Tốc (Controller/PCU)',
        code: bit6 != null ? 'ERR-${bit6.code}' : 'ERR-064',
        isHealthy: bit6 == null,
        severity: bit6 == null ? 'Tốt' : (bit6.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit6?.detail ??
            'Mã cấu hình phần cứng bộ điều tốc khớp với định danh model trong NVS.',
        recommendation: bit6 != null
            ? 'Phát hiện sai khớp phần cứng bộ điều tốc / PCU với model xe. Đưa xe về trạm dịch vụ để cấu hình lại.'
            : 'Bộ điều tốc và ECU đồng bộ chính xác.',
      ),
      ObdDiagnosticItem(
        id: 7,
        name: bit7?.title ?? 'Trạng Thái Khóa Dịch Vụ Đội Xe',
        code: bit7 != null ? 'ERR-${bit7.code}' : 'ERR-128',
        isHealthy: bit7 == null,
        severity: bit7 == null ? 'Tốt' : (bit7.critical ? 'Khẩn cấp' : 'Cảnh báo'),
        description: bit7?.detail ??
            'Xe không bị giới hạn hoặc vô hiệu hóa bởi mô-đun quản lý đội xe.',
        recommendation: bit7 != null
            ? 'Xe đang bị khóa dịch vụ đội xe (grab-dsvc). Liên hệ bộ phận hỗ trợ đội xe để kích hoạt lại.'
            : 'Trạng thái kích hoạt xe bình thường.',
      ),
      ObdDiagnosticItem(
        id: 8,
        name: 'Bảo Vệ Pack & Cell Pin (BMS)',
        code: 'BMS-PROT',
        isHealthy: !isBmsProtFault,
        severity: isBmsProtFault ? 'Khẩn cấp' : 'Tốt',
        description: hasBmsProtFlag
            ? 'BMS báo cờ bảo vệ pack/cell (protection=0x${battery.protection.toRadixString(16).toUpperCase()}, error=${battery.error}).'
            : (isUnderVoltage
                ? 'Điện áp pack pin (${packVoltage.toStringAsFixed(1)}V) thấp hơn ngưỡng cắt ${cutoffV.toStringAsFixed(0)}V.'
                : 'Không có cờ bảo vệ quá áp/thấp áp/quá dòng từ BMS (${packVoltage.toStringAsFixed(1)}V).'),
        recommendation: isBmsProtFault
            ? 'Cắm sạc hoặc cho xe nghỉ. Nếu cờ bảo vệ BMS không tự xóa, kiểm tra độ lệch áp cell và liên hệ bảo hành.'
            : 'Hệ thống bảo vệ pack pin BMS hoạt động ổn định.',
      ),
      ObdDiagnosticItem(
        id: 9,
        name: 'Nhiệt Độ Khối Pin (BMS NTC)',
        code: 'BMS-TEMP-NTC',
        isHealthy: !isBmsOverTemp,
        severity: isBmsOverTemp ? 'Khẩn cấp' : 'Tốt',
        description: isBmsOverTemp
            ? 'Cảm biến NTC phát hiện nhiệt độ pack pin vượt ngưỡng an toàn (${maxNtc.toStringAsFixed(1)}°C > 55°C).'
            : 'Nhiệt độ khối cell pin nằm trong vùng tối ưu (${maxNtc.toStringAsFixed(1)}°C).',
        recommendation: isBmsOverTemp
            ? 'CẢNH BÁO: Tắt nguồn xe ngay và không cắm sạc cho tới khi khối pin nguội hẳn.'
            : 'Điều kiện nhiệt độ cell pin lý tưởng.',
      ),
      ObdDiagnosticItem(
        id: 10,
        name: 'Nhiệt Độ ECU & Động Cơ',
        code: 'THERM-SYS',
        isHealthy: !isThermalFault,
        severity: isThermalFault ? 'Cảnh báo' : 'Tốt',
        description: isThermalFault
            ? 'Phát hiện quá nhiệt hệ thống truyền động (ECU: ${ecuTemp.toStringAsFixed(1)}°C, Motor: ${motorTemp.toStringAsFixed(1)}°C).'
            : 'Nhiệt độ biến tần ECU (${ecuTemp.toStringAsFixed(1)}°C) và động cơ (${motorTemp.toStringAsFixed(1)}°C) ổn định.',
        recommendation: isThermalFault
            ? 'Giảm tốc độ, tránh ép ga kéo dài và cho xe nghỉ ở nơi thoáng mát 10–15 phút.'
            : 'Hệ thống tản nhiệt ECU và động cơ hoạt động hiệu quả.',
      ),
    ];

    // Bổ sung các bit lỗi khác (bit 1 hoặc bit 8..31) nếu firmware phát sinh
    var nextId = items.length + 1;
    const knownCoreBits = {0, 2, 3, 4, 5, 6, 7};
    for (final extra in decodedErrors) {
      if (!knownCoreBits.contains(extra.bit)) {
        final errCode = 'ERR-${extra.code}';
        items.add(
          ObdDiagnosticItem(
            id: nextId++,
            name: extra.title,
            code: errCode,
            isHealthy: false,
            severity: extra.critical ? 'Khẩn cấp' : 'Cảnh báo',
            description: extra.detail,
            recommendation:
                'Ghi lại mã lỗi $errCode (bit ${extra.bit}, mask 0x${errorCode.toRadixString(16).toUpperCase()}) và liên hệ kỹ thuật Dat Bike.',
          ),
        );
      }
    }

    return items;
  }
}
