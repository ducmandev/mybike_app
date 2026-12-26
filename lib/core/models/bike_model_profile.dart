import 'dart:math' as math;

/// 4 thế hệ kiến trúc kỹ thuật của dòng xe Dat Bike
enum BikeGeneration {
  /// Thế hệ 1: Weaver / Weaver 200 / Weaver 200B / Weaver++ (MainPCB ESP32 Classic, không VCU)
  gen1Weaver,

  /// Thế hệ 2: Quantum First-Gen (4 bo mạch phân tán CAN 500kbps, không VCU)
  gen2Quantum,

  /// Thế hệ 3: Quantum S Series (All-in-One ESP32-S3 VCU kiêm Taplo DMA + BLE + NFC)
  gen3QuantumS,

  /// Thế hệ 4: Era Series (ESP32-S3 VCU + PCU điều khiển sạc thông minh ChargerOp)
  gen4Era,
}

/// Loại hóa học và cấu hình pack pin thực tế của xe (20S NMC hoặc 23S LFP — KHÔNG BAO GIỜ 24S)
enum BatteryChemistry {
  /// Pin Lithium-ion Ternary NMC 20S (20S9P ~72V danh định: 60.0V cạn - 84.0V đầy)
  nmc20s,

  /// Pin Lithium Sắt Photphat LFP 23S (23S6P ~73.6V danh định: 64.0V cạn - 83.95V đầy)
  lfp23s6p,

  /// Pin LFP 23S4P (~4.3 kWh trên Quantum S3 & Era)
  lfp23s4p,
}

/// 11 biến thể model xe Dat Bike chuẩn xác từ Firmware (`bikeModel` ID 0..10)
enum BikeModel {
  w200('W200', 'Dat Bike Weaver 200', BikeGeneration.gen1Weaver, BatteryChemistry.nmc20s, 200),
  w200b('W200B', 'Dat Bike Weaver 200B', BikeGeneration.gen1Weaver, BatteryChemistry.nmc20s, 200),
  wPlus('W++', 'Dat Bike Weaver++', BikeGeneration.gen1Weaver, BatteryChemistry.nmc20s, 200),
  qt('QT', 'Dat Bike Quantum', BikeGeneration.gen2Quantum, BatteryChemistry.lfp23s6p, 270),
  qtS1('QT_S1', 'Dat Bike Quantum S1', BikeGeneration.gen3QuantumS, BatteryChemistry.lfp23s6p, 285),
  qtS2('QT_S2', 'Dat Bike Quantum S2', BikeGeneration.gen3QuantumS, BatteryChemistry.lfp23s6p, 285),
  qtS2_3kw('QT_S2_3kw', 'Dat Bike Quantum S2 (3kW)', BikeGeneration.gen3QuantumS, BatteryChemistry.lfp23s6p, 285),
  qtS3('QT_S3', 'Dat Bike Quantum S3', BikeGeneration.gen3QuantumS, BatteryChemistry.lfp23s4p, 200),
  qtS3_3kw('QT_S3_3kw', 'Dat Bike Quantum S3 (3kW)', BikeGeneration.gen3QuantumS, BatteryChemistry.lfp23s4p, 200),
  eraE1('ERA_E1', 'Dat Bike Era E1', BikeGeneration.gen4Era, BatteryChemistry.lfp23s4p, 200),
  eraE2('ERA_E2', 'Dat Bike Era E2', BikeGeneration.gen4Era, BatteryChemistry.lfp23s4p, 200);

  const BikeModel(
    this.code,
    this.displayName,
    this.generation,
    this.batteryChemistry,
    this.maxRangeKm,
  );

  final String code;
  final String displayName;
  final BikeGeneration generation;
  final BatteryChemistry batteryChemistry;

  /// Quãng đường tối đa công bố theo từng model (km).
  final int maxRangeKm;

  /// Số cell nối tiếp thực tế của pack pin: 20 (NMC) hoặc 23 (LFP) — không bao giờ 24.
  int get seriesCells => batteryChemistry == BatteryChemistry.nmc20s ? 20 : 23;

  /// Nhãn cấu hình topology pack pin thực tế.
  String get packTopologyLabel {
    switch (batteryChemistry) {
      case BatteryChemistry.nmc20s:
        return '20S9P NMC';
      case BatteryChemistry.lfp23s6p:
        return '23S6P LFP';
      case BatteryChemistry.lfp23s4p:
        return '23S4P LFP';
    }
  }

  /// Xe có hỗ trợ khóa điện tử chống trộm (ARM/LOCK mode qua BLE) không?
  /// Dòng Weaver (`W200`, `W200B`, `W++`) KHÔNG hỗ trợ (firmware trả lỗi model < 3).
  bool get supportsImmobilizerLock => generation != BikeGeneration.gen1Weaver;

  /// Xe có trang bị IMU hỗ trợ khởi hành ngang dốc (SlopeOp) không?
  bool get supportsSlopeOp =>
      generation == BikeGeneration.gen3QuantumS || generation == BikeGeneration.gen4Era;

  /// Xe có bộ điều khiển sạc thông minh đa cấp (ChargerOp Standard/Fast/Boost) qua bo PCU không?
  /// Chỉ phần cứng dòng Era (`ERA_E1`, `ERA_E2`) hỗ trợ.
  bool get supportsChargerOp => generation == BikeGeneration.gen4Era;
  bool get supportsChargingProfile => supportsChargerOp;

  /// Xe có đầu đọc thẻ NFC vật lý ở đầu xe / taplo không?
  bool get hasNfcTaplo => generation != BikeGeneration.gen1Weaver;

  /// Xe có bo MainPCB riêng biệt không (ngược lại là All-in-One VCU)?
  bool get hasDiscreteMainPcb =>
      generation == BikeGeneration.gen1Weaver || generation == BikeGeneration.gen2Quantum;

  /// Điện áp danh định của pack pin (Volt)
  double get nominalVoltage =>
      batteryChemistry == BatteryChemistry.nmc20s ? 72.0 : 73.6;

  /// Điện áp cắt khi cạn pin (Volt - 0% SoC)
  double get cutoffVoltage =>
      batteryChemistry == BatteryChemistry.nmc20s ? 60.0 : 64.0;

  /// Điện áp sạc đầy tối đa (Volt - 100% SoC)
  double get fullVoltage =>
      batteryChemistry == BatteryChemistry.nmc20s ? 84.0 : 83.95;

  /// Ước tính phần trăm SoC dựa trên hóa học cell pin và điện áp pack
  double calculateSocFromVoltage(double packVoltage) {
    if (packVoltage <= cutoffVoltage) return 0.0;
    if (packVoltage >= fullVoltage) return 100.0;

    if (batteryChemistry == BatteryChemistry.nmc20s) {
      final soc = ((packVoltage - cutoffVoltage) / (fullVoltage - cutoffVoltage)) * 100.0;
      return math.max(0.0, math.min(100.0, soc));
    } else {
      const ocvPoints = <List<double>>[
        [64.0, 0.0],
        [69.0, 5.0],
        [71.3, 10.0],
        [73.1, 20.0],
        [73.6, 40.0],
        [74.5, 70.0],
        [75.9, 85.0],
        [78.2, 95.0],
        [83.95, 100.0],
      ];

      for (var i = 0; i < ocvPoints.length - 1; i++) {
        final vLow = ocvPoints[i][0];
        final vHigh = ocvPoints[i + 1][0];
        if (packVoltage >= vLow && packVoltage <= vHigh) {
          final socLow = ocvPoints[i][1];
          final socHigh = ocvPoints[i + 1][1];
          final ratio = (packVoltage - vLow) / (vHigh - vLow);
          return socLow + ratio * (socHigh - socLow);
        }
      }
      return 100.0;
    }
  }

  /// Nhận diện model từ chuỗi định danh (Tên BLE, Serial WMI, VIN hoặc mã NVS)
  static BikeModel resolve({
    String? deviceName,
    String? vinOrSerial,
    String? modelString,
  }) {
    // 1. Kiểm tra trực tiếp từ modelString (từ NVS 4aae98e9 hoặc Garage)
    if (modelString != null && modelString.trim().isNotEmpty) {
      final norm = modelString.trim().toUpperCase();
      for (final m in BikeModel.values) {
        if (m.code.toUpperCase() == norm || m.displayName.toUpperCase() == norm) {
          return m;
        }
      }
      final compact = norm.replaceAll(RegExp(r'[\s\-]+'), '_');
      for (final m in BikeModel.values) {
        if (m.code.toUpperCase() == compact) return m;
      }
      if (norm.contains('S2') && norm.contains('3KW')) return BikeModel.qtS2_3kw;
      if (norm.contains('S3') && norm.contains('3KW')) return BikeModel.qtS3_3kw;
      if (norm.contains('QUANTUM S1') || norm.contains('QT_S1')) return BikeModel.qtS1;
      if (norm.contains('QUANTUM S2') || norm.contains('QT_S2')) return BikeModel.qtS2;
      if (norm.contains('QUANTUM S3') || norm.contains('QT_S3')) return BikeModel.qtS3;
      if (norm.contains('ERA E1') || norm.contains('ERA_E1')) return BikeModel.eraE1;
      if (norm.contains('ERA E2') || norm.contains('ERA_E2')) return BikeModel.eraE2;
      if (norm.contains('WEAVER 200B') || norm.contains('W200B')) return BikeModel.w200b;
      if (norm.contains('WEAVER++') || norm.contains('W++')) return BikeModel.wPlus;
      if (norm.contains('WEAVER 200') || norm.contains('W200')) return BikeModel.w200;
      if (norm == 'QUANTUM' || norm == 'DAT BIKE QUANTUM') return BikeModel.qt;
    }

    // 2. Nhận diện từ tiền tố số khung (VIN Mask) theo chuẩn Dat Bike
    if (vinOrSerial != null && vinOrSerial.trim().isNotEmpty) {
      final vin = vinOrSerial.trim().toUpperCase();
      if (vin.contains('W200B')) return BikeModel.w200b;
      if (vin.startsWith('RL9C1FNLS') || vin.contains('W200')) {
        return BikeModel.w200;
      }
      if (vin.contains('W++') || vin.contains('WPLUS')) {
        return BikeModel.wPlus;
      }
      if (vin.startsWith('RX5C5FMKM') || vin.contains('FMKM') || vin.contains('ERA_E1')) {
        return BikeModel.eraE1;
      }
      if (vin.startsWith('RX5C5FMLM') || vin.contains('FMLM') || vin.contains('ERA_E2')) {
        return BikeModel.eraE2;
      }
      if (vin.contains('FNSS')) {
        return BikeModel.qt;
      }
      if (vin.contains('MJ') || vin.contains('QT_S3') || vin.contains('QTS3')) {
        return BikeModel.qtS3;
      }
      if (vin.contains('MH') || vin.contains('QT_S2') || vin.contains('QTS2')) {
        return BikeModel.qtS2;
      }
      if (vin.contains('NG') ||
          vin.contains('QT_S1') ||
          vin.contains('QTS1') ||
          vin.startsWith('RL9C') ||
          vin.startsWith('RX5C')) {
        return BikeModel.qtS1;
      }
    }

    // 3. Nhận diện từ tên thiết bị BLE quảng bá (Advertised Name)
    if (deviceName != null && deviceName.trim().isNotEmpty) {
      final name = deviceName.trim().toUpperCase();
      if (name.startsWith('W200B')) return BikeModel.w200b;
      if (name.startsWith('W200')) return BikeModel.w200;
      if (name.startsWith('W++') || name.startsWith('WEAVER++')) return BikeModel.wPlus;
      if (name.startsWith('WEAVER')) return BikeModel.w200;
      if (name.startsWith('ERA-E1') || name.startsWith('ERAE1') || name.startsWith('ERA_E1')) {
        return BikeModel.eraE1;
      }
      if (name.startsWith('ERA-E2') || name.startsWith('ERAE2') || name.startsWith('ERA_E2')) {
        return BikeModel.eraE2;
      }
      if (name.startsWith('ERA')) return BikeModel.eraE1;
      if (name.startsWith('QTS3') || name.startsWith('QT-S3') || name.startsWith('QT_S3')) {
        return BikeModel.qtS3;
      }
      if (name.startsWith('QTS2') || name.startsWith('QT-S2') || name.startsWith('QT_S2')) {
        return BikeModel.qtS2;
      }
      if (name.startsWith('QTS1') ||
          name.startsWith('QT-S1') ||
          name.startsWith('QT_S1') ||
          name.startsWith('QTS')) {
        return BikeModel.qtS1;
      }
      if (name.startsWith('QT') || name.startsWith('QUANTUM')) return BikeModel.qt;
    }

    // Mặc định an toàn cho các dòng xe phổ biến hiện tại là Quantum S1
    return BikeModel.qtS1;
  }
}
