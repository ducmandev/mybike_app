import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/proto/bike_log.dart';
import 'package:mybike_app/features/settings/vehicle_settings_screen.dart';

class MockBleController extends BleController {
  final BleState initialState;
  int findBikeBeepCalls = 0;
  final List<String?> savedPairingTokenOverrides = [];
  String? _overrideToken;

  MockBleController(this.initialState)
      : _overrideToken = initialState.pairingTokenOverride;

  @override
  BleState build() => initialState;

  @override
  String? get pairingTokenOverride => _overrideToken;

  @override
  Future<void> setPairingTokenOverride(String? token) async {
    _overrideToken = token;
    savedPairingTokenOverrides.add(token);
    if (token != null) {
      state = state.copyWith(pairingTokenOverride: token);
    } else {
      state = BleState(
        phase: state.phase,
        bikeName: state.bikeName,
        firmwareVersion: state.firmwareVersion,
        frameSerial: state.frameSerial,
        vescProgActive: state.vescProgActive,
        pairingTokenOverride: null,
      );
    }
  }

  @override
  Future<String?> readDeviceSerial() async => 'DATBIKE-TEST-SERIAL-12345';

  @override
  Future<void> refreshFwSettings() async {}

  @override
  Future<String> findBikeBeep() async {
    findBikeBeepCalls++;
    return 'Đã phát 1 tiếng còi tìm xe.';
  }
}

void main() {
  testWidgets('VehicleSettingsScreen renders on 320dp narrow screen without overflow', (tester) async {
    tester.view.physicalSize = const Size(320 * 2.0, 640 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final mockController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum S',
        firmwareVersion: '1.15.0',
        frameSerial: 'DATBIKE-QUANTUM-2024-VN-009823487192',
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleProvider.overrideWith(() => mockController),
        ],
        child: const MaterialApp(
          home: VehicleSettingsScreen(),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Cài đặt xe'), findsOneWidget);
    expect(find.textContaining('Firmware: 1.15.0'), findsOneWidget);
  });

  testWidgets('VehicleSettingsScreen handles long frame serial without breaking layout', (tester) async {
    tester.view.physicalSize = const Size(360 * 2.0, 780 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    const superLongSerial = 'DB-EXTRA-LONG-VIN-CODE-2024-QUANTUM-VN-99887766554433';
    final mockController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum Pro',
        frameSerial: superLongSerial,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleProvider.overrideWith(() => mockController),
        ],
        child: const MaterialApp(
          home: VehicleSettingsScreen(),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('DB-EXTRA-LONG-VIN'), findsWidgets);
    // Does not hardcode 1.14.0 when firmwareVersion is unknown
    expect(find.textContaining('Firmware: 1.14.0'), findsNothing);
    expect(find.textContaining('Firmware: Chưa đồng bộ'), findsOneWidget);
  });

  testWidgets('VehicleSettingsScreen renders with textScaleFactor 1.4 without overflow', (tester) async {
    tester.view.physicalSize = const Size(360 * 2.0, 780 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final mockController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Weaver++',
        firmwareVersion: '1.15.0',
        frameSerial: 'DBW-2023-8888',
      ),
    );

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          textScaler: TextScaler.linear(1.4),
          size: Size(360, 780),
        ),
        child: ProviderScope(
          overrides: [
            bleProvider.overrideWith(() => mockController),
          ],
          child: const MaterialApp(
            home: VehicleSettingsScreen(),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('VehicleSettingsScreen falls back to telemetry.frame when frameSerial is null', (tester) async {
    final mockController = MockBleController(
      BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum',
        frameSerial: null,
        lastTelemetry: BikeLogMsg()..frame = 'FRAME-TELEMETRY-9999',
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleProvider.overrideWith(() => mockController),
        ],
        child: const MaterialApp(
          home: VehicleSettingsScreen(),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('FRAME-TELEMETRY-9999'), findsOneWidget);
    expect(find.text('ĐÃ ĐỒNG BỘ'), findsOneWidget);
  });

  testWidgets('VehicleSettingsScreen copy and read button interaction works cleanly', (tester) async {
    final mockController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum S',
        frameSerial: 'DBQ-SERIAL-2024-TEST',
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleProvider.overrideWith(() => mockController),
        ],
        child: const MaterialApp(
          home: VehicleSettingsScreen(),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final copyButton = find.byIcon(Icons.copy_rounded);
    expect(copyButton, findsOneWidget);
    await tester.tap(copyButton);
    await tester.pump();
    expect(tester.takeException(), isNull);

    final refreshBtn = find.text('Đọc lại');
    expect(refreshBtn, findsOneWidget);
    await tester.tap(refreshBtn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('VehicleSettingsScreen hides VESC DEV MODE when inactive and shows read-only warning when active', (tester) async {
    final normalController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum S1',
        vescProgActive: false,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [bleProvider.overrideWith(() => normalController)],
        child: const MaterialApp(home: VehicleSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('VESC DEV MODE'), findsNothing);
    // Removed ECU distanceMode boolean toggle
    expect(find.text('TỰ ĐỘNG KHÓA / MỞ THEO KHOẢNG CÁCH'), findsNothing);

    final stuckController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum S1',
        vescProgActive: true,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        key: const ValueKey('vesc_stuck'),
        overrides: [bleProvider.overrideWith(() => stuckController)],
        child: const MaterialApp(home: VehicleSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('CẢNH BÁO: VESC DEV MODE ĐANG BẬT'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('CẢNH BÁO: VESC DEV MODE ĐANG BẬT'), findsOneWidget);
    expect(find.textContaining('power-cycle'), findsOneWidget);
    // Strictly read-only — no write/recovery toggle button
    expect(find.text('KHÔI PHỤC KẾT NỐI ĐỘNG CƠ'), findsNothing);
  });

  testWidgets('VehicleSettingsScreen uses accurate single-beep Find-Bike control and Custom Pairing Token input', (tester) async {
    final mockController = MockBleController(
      const BleState(
        phase: BlePhase.connected,
        bikeName: 'Quantum S1',
        firmwareVersion: '1.15.0',
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [bleProvider.overrideWith(() => mockController)],
        child: const MaterialApp(home: VehicleSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Fake Staccato / SOS pattern copy is completely gone
    expect(find.textContaining('Double Staccato'), findsNothing);
    expect(find.textContaining('Urgent SOS'), findsNothing);
    expect(find.textContaining('450ms'), findsNothing);

    final beepBtn = find.text('PHÁT 1 TIẾNG CÒI TÌM XE');
    await tester.scrollUntilVisible(
      beepBtn,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(beepBtn);
    await tester.pumpAndSettle();
    expect(mockController.findBikeBeepCalls, 1);

    // Expand Advanced section & save Custom Pairing Token (FW 1.16+)
    final advancedTile = find.text('NÂNG CAO & VẬN HÀNH THỬ NGHIỆM');
    await tester.scrollUntilVisible(
      advancedTile,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(advancedTile);
    await tester.pumpAndSettle();

    expect(find.text('Custom Pairing Token (FW 1.16+)'), findsOneWidget);
    await tester.enterText(
      find.byType(TextField),
      '11111111-2222-3333-4444-555555555555',
    );
    final saveBtn = find.text('LƯU TOKEN');
    await tester.ensureVisible(saveBtn);
    await tester.tap(saveBtn);
    await tester.pumpAndSettle();

    expect(
      mockController.savedPairingTokenOverrides.last,
      '11111111-2222-3333-4444-555555555555',
    );
  });
}
