import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/proto/bike_log.dart';
import 'package:mybike_app/ui/gauge.dart';
import 'package:mybike_app/ui/widgets.dart';
import 'package:mybike_app/features/dashboard/dashboard_screen.dart';

class _DashTestBleController extends BleController {
  final BleState initialState;
  _DashTestBleController(this.initialState);

  @override
  BleState build() => initialState;
}

void main() {
  testWidgets('SpeedGauge renders responsively without errors at various sizes', (tester) async {
    for (final size in [160.0, 200.0, 240.0, 280.0]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SpeedGauge(
                size: size,
                speed: 45.6,
                maxSpeed: 100,
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('MetricTile fits within narrow constrained containers without overflow', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 95,
              child: MetricTile(
                icon: Icons.battery_charging_full_rounded,
                label: 'PIN (100%)',
                value: '12580',
                unit: 'km',
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('DashboardScreen renders without overflow on narrow screen (320dp)', (tester) async {
    tester.view.physicalSize = const Size(320 * 2.0, 640 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: DashboardScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('CHUYẾN ĐI (TRIP A)'), findsOneWidget);
    expect(find.text('SỨC KHỎE & MÃ LỖI'), findsOneWidget);
  });

  testWidgets('DashboardScreen renders without overflow on large text scale (1.3x)', (tester) async {
    tester.view.physicalSize = const Size(360 * 2.0, 740 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            textScaler: TextScaler.linear(1.3),
            size: Size(360, 740),
          ),
          child: const ProviderScope(
            child: DashboardScreen(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('DashboardScreen renders in landscape cockpit HUD mode without overflow', (tester) async {
    tester.view.physicalSize = const Size(800 * 2.0, 390 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: DashboardScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(SpeedGauge), findsOneWidget);
  });

  testWidgets('DashboardScreen toggles independent speedometer and map zoom modes in portrait', (tester) async {
    tester.view.physicalSize = const Size(380 * 2.0, 800 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: DashboardScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final speedZoomBtn = find.byTooltip('Phóng to đồng hồ tốc độ');
    expect(speedZoomBtn, findsOneWidget);

    await tester.tap(speedZoomBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final exitSpeedZoomBtn = find.byTooltip('Thu nhỏ về mặc định');
    expect(exitSpeedZoomBtn, findsOneWidget);

    await tester.tap(exitSpeedZoomBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final mapZoomBtn = find.byTooltip('Phóng to bản đồ');
    expect(mapZoomBtn, findsOneWidget);

    await tester.tap(mapZoomBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final exitMapZoomBtn = find.byTooltip('Thu nhỏ về mặc định');
    expect(exitMapZoomBtn, findsWidgets);

    await tester.tap(exitMapZoomBtn.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byTooltip('Phóng to đồng hồ tốc độ'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DashboardScreen displays real firmwareVersion, SUPER (S) / TURTLE (T) modes, dynamic pack topology, and bitmask errors', (tester) async {
    tester.view.physicalSize = const Size(390 * 2.0, 900 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final superTelemetry = BikeLogMsg()
      ..state = BikeState.super_
      ..speed = 42.0
      ..voltage = 75.2
      ..percent = 80
      ..error = 0x08; // Bit 3: Throttle/input high-voltage fault

    final controller = _DashTestBleController(
      BleState(
        phase: BlePhase.connected,
        bikeName: 'Dat Bike Quantum S1',
        bikeModel: BikeModel.qtS1,
        firmwareVersion: '1.15.0',
        lastTelemetry: superTelemetry,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [bleProvider.overrideWith(() => controller)],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Chế độ SUPER (S), không phải SPORT (S)
    expect(find.text('SUPER (S)'), findsOneWidget);
    expect(find.text('SPORT (S)'), findsNothing);

    // Chuyển sang tab Sức khỏe & Mã lỗi để kiểm tra decodeBikeErrorMask + pack topology + real firmwareVersion
    await tester.tap(find.text('SỨC KHỎE & MÃ LỖI'));
    await tester.pumpAndSettle();

    expect(find.textContaining('ERR-008'), findsOneWidget);
    expect(find.textContaining('24-Cell'), findsNothing);
    expect(find.textContaining('23S6P LFP'), findsWidgets);

    // Cuộn xuống kiểm tra firmware version thật (1.15.0, không hardcode 1.14.0)
    final fwFinder = find.text('1.15.0');
    await tester.scrollUntilVisible(fwFinder, 300, scrollable: find.byType(Scrollable).first);
    expect(fwFinder, findsOneWidget);
    expect(find.text('1.14.0'), findsNothing);
  });

  testWidgets('DashboardScreen displays TURTLE (T) mode (not Eco)', (tester) async {
    final turtleTelemetry = BikeLogMsg()
      ..state = BikeState.turtle
      ..speed = 15.0
      ..voltage = 66.0
      ..percent = 8;

    final controller = _DashTestBleController(
      BleState(
        phase: BlePhase.connected,
        bikeName: 'Dat Bike Weaver 200',
        bikeModel: BikeModel.w200,
        firmwareVersion: '1.15.0',
        lastTelemetry: turtleTelemetry,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [bleProvider.overrideWith(() => controller)],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    expect(find.text('TURTLE (T)'), findsOneWidget);
    expect(find.textContaining('ECO'), findsNothing);
    expect(find.text('BẢO VỆ (T)'), findsNothing);
  });
}
