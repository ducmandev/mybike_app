import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/proto/bike_log.dart';
import 'package:mybike_app/core/services/battery_diagnostics_service.dart';
import 'package:mybike_app/features/battery/battery_diagnostics_screen.dart';
import 'package:mybike_app/features/charging/charging_screen.dart';

class _TestBleController extends BleController {
  final BleState initialState;
  _TestBleController(this.initialState);

  @override
  BleState build() => initialState;

  @override
  Future<void> fetchBatteryDetails() async {}
}

void main() {
  group('BatteryDiagnosticsService Tests', () {
    test('Offline / No BMS telemetry returns empty cells and unknown balance grade', () {
      final report = BatteryDiagnosticsService.analyze(
        telemetry: BikeLogMsg()
          ..voltage = 84.0
          ..phase = 0.0,
        battery: null,
      );

      // Tuyệt đối không sinh mảng cell giả mạo
      expect(report.cellVoltages, isEmpty);
      expect(report.cellCount, 0);
      expect(report.isSimulated, isTrue);
      expect(report.balanceGrade, CellBalanceGrade.unknown);
      expect(report.deltaVoltageMv, 0.0);
      expect(report.packConfigName, 'Đang chờ BMS...');
    });

    test('Offline without telemetry or battery reports hasLiveTelemetry false and OBD waiting', () {
      final report = BatteryDiagnosticsService.analyze(
        telemetry: null,
        battery: null,
      );

      expect(report.hasLiveTelemetry, isFalse);
      expect(report.safetyScore, 0);
      expect(report.motorThermal.temperature, 0.0);
      expect(report.ecuThermal.temperature, 0.0);
      expect(report.bmsThermal.temperature, 0.0);
      expect(report.internalResistanceMo, 0.0);
      expect(report.decodedErrors, isEmpty);
      expect(report.obdItems, isNotEmpty);
      expect(report.obdItems.every((item) => item.severity == 'Chờ kết nối'), isTrue);
    });

    test('Real BMS telemetry with 23S LFP and 20S NMC cells returns exact cell count and real balance', () {
      final lfp23Voltages = List.generate(23, (i) => 3.250 + (i * 0.001));
      final bmsLfp = BatteryLogMsg()
        ..voltage = 74.9
        ..current = -5.0
        ..cellVols = lfp23Voltages;

      final lfpReport = BatteryDiagnosticsService.analyze(
        battery: bmsLfp,
        bikeModel: BikeModel.qtS1,
      );

      expect(lfpReport.cellVoltages.length, 23);
      expect(lfpReport.cellCount, 23);
      expect(lfpReport.isSimulated, isFalse);
      expect(lfpReport.packConfigName, '23S (23 Cell)');
      expect(lfpReport.maxCellVoltage, closeTo(3.272, 0.001));
      expect(lfpReport.minCellVoltage, closeTo(3.250, 0.001));
      expect(lfpReport.balanceGrade, CellBalanceGrade.good);

      final nmc20Voltages = List.generate(20, (i) => 3.700 + (i * 0.0005));
      final bmsNmc = BatteryLogMsg()
        ..voltage = 74.1
        ..current = -3.0
        ..cellVols = nmc20Voltages;

      final nmcReport = BatteryDiagnosticsService.analyze(
        battery: bmsNmc,
        bikeModel: BikeModel.w200,
      );
      expect(nmcReport.cellCount, 20);
      expect(nmcReport.packConfigName, '20S (20 Cell)');
      expect(nmcReport.balanceGrade, CellBalanceGrade.excellent);
    });

    test('Binary-verified Dashboard error bitmask decodes single and combined bits accurately (never VESC enum)', () {
      // Bit 3 (0x08 = 008): Throttle/input > 3.0V
      // Bit 5 (0x20 = 032): BMS pack profile mismatch
      final telemetry = BikeLogMsg()
        ..voltage = 74.5
        ..error = (1 << 3) | (1 << 5); // 0x28 = 40

      final report = BatteryDiagnosticsService.analyze(
        telemetry: telemetry,
        bikeModel: BikeModel.qtS1,
      );

      expect(report.rawErrorCode, 0x28);
      expect(report.decodedErrors.map((e) => e.bit).toSet(), {3, 5});

      // Không còn dùng mã giả VESC-FAULT-03 / VESC-FAULT-04
      expect(report.obdItems.any((item) => item.code.startsWith('VESC-FAULT')), isFalse);

      final throttleItem = report.obdItems.firstWhere((item) => item.code == 'ERR-008');
      final bmsMismatchItem = report.obdItems.firstWhere((item) => item.code == 'ERR-032');
      final voltageMismatchItem = report.obdItems.firstWhere((item) => item.code == 'ERR-001');
      final grabItem = report.obdItems.firstWhere((item) => item.code == 'ERR-128');

      expect(throttleItem.isHealthy, isFalse);
      expect(bmsMismatchItem.isHealthy, isFalse);
      expect(voltageMismatchItem.isHealthy, isTrue);
      expect(grabItem.isHealthy, isTrue);
    });

    test('Unknown future error bit (>= 8) is preserved as generic unhealthy item', () {
      final telemetry = BikeLogMsg()
        ..voltage = 75.0
        ..error = 1 << 9; // 0x200

      final report = BatteryDiagnosticsService.analyze(telemetry: telemetry);
      expect(report.decodedErrors.length, 1);
      expect(report.decodedErrors.first.bit, 9);
      expect(report.obdItems.any((i) => !i.isHealthy && i.code == 'ERR-${report.decodedErrors.first.code}'), isTrue);
    });

    test('BMS protection flags from BatteryLogMsg (84c7be0b) are flagged even when telemetry.error == 0', () {
      final telemetry = BikeLogMsg()
        ..voltage = 74.2
        ..error = 0;
      final bms = BatteryLogMsg()
        ..voltage = 74.2
        ..protection = 0x04;

      final report = BatteryDiagnosticsService.analyze(
        telemetry: telemetry,
        battery: bms,
        bikeModel: BikeModel.qtS1,
      );

      expect(report.decodedErrors, isEmpty);
      final bmsProt = report.obdItems.firstWhere((i) => i.code == 'BMS-PROT');
      expect(bmsProt.isHealthy, isFalse);
      expect(bmsProt.severity, 'Khẩn cấp');
    });
  });

  group('ChargingScreen Era-Only Gating & Dynamic Pack Specs UI Tests', () {
    testWidgets('Era E1 shows Standard/Fast/Boost charging profile pills and dynamic pack specs', (tester) async {
      final controller = _TestBleController(
        const BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Era E1',
          bikeModel: BikeModel.eraE1,
          chargingProfile: 1,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: ChargingScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.text('Standard'), findsOneWidget);
      expect(find.text('Fast'), findsOneWidget);
      expect(find.text('Boost'), findsOneWidget);
      expect(find.textContaining('mặc định lưu NVS'), findsOneWidget);
      expect(find.textContaining('chỉ phiên hiện tại'), findsOneWidget);

      // Thông số pack động từ BikeModel (không hardcode 24 Cell hay 72V Li-ion)
      expect(find.textContaining('23S4P LFP'), findsWidgets);
      expect(find.textContaining('24 Cell'), findsNothing);
      expect(find.textContaining('72V Li-ion'), findsNothing);
    });

    testWidgets('Quantum S1 and Weaver 200 hide Era charging profile selector and show Era-only notice', (tester) async {
      for (final model in const [BikeModel.qtS1, BikeModel.w200]) {
        expect(model.supportsChargingProfile, isFalse);
        final controller = _TestBleController(
          BleState(
            phase: BlePhase.connected,
            bikeName: model.displayName,
            bikeModel: model,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            key: ValueKey(model),
            overrides: [bleProvider.overrideWith(() => controller)],
            child: const MaterialApp(home: ChargingScreen()),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        expect(find.text('Cấu Hình Profile Sạc (Era 8a2b0d10)'), findsNothing);
        expect(find.textContaining('Profile sạc nhanh chỉ hỗ trợ trên dòng Era'), findsOneWidget);
        expect(find.textContaining(model.packTopologyLabel), findsWidgets);
        expect(find.textContaining('24 Cell'), findsNothing);
      }
    });
  });

  group('BatteryDiagnosticsScreen UI Tests', () {
    testWidgets('Renders ECU Error Bitmask (not VESC mc_fault_code) and dynamic pack topology', (tester) async {
      final telemetry = BikeLogMsg()
        ..voltage = 74.5
        ..percent = 70
        ..error = 0x08; // Bit 3: Throttle/input high-voltage fault

      final controller = _TestBleController(
        BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Quantum S1',
          bikeModel: BikeModel.qtS1,
          lastTelemetry: telemetry,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: BatteryDiagnosticsScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final bitmaskFinder = find.text('ECU Error Bitmask:');
      await tester.scrollUntilVisible(bitmaskFinder, 300, scrollable: find.byType(Scrollable).first);
      expect(bitmaskFinder, findsOneWidget);
      expect(find.text('0x08 (008)'), findsOneWidget);
      expect(find.textContaining('VESC mc_fault_code'), findsNothing);
      expect(find.textContaining('24-Cell'), findsNothing);
    });
  });
}
