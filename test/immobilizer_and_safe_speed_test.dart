import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/proto/bike_log.dart';
import 'package:mybike_app/features/dashboard/dashboard_screen.dart';
import 'package:mybike_app/features/home/my_bike_screen.dart';
import 'package:mybike_app/ui/app_theme.dart';

class TestBleController extends BleController {
  final BleState initialState;
  TestBleController(this.initialState);

  @override
  BleState build() => initialState;

  @override
  Future<void> refreshFwSettings() async {}
}

void main() {
  group('Proximity Automation V2 (§4.6) toggles', () {
    test('walkUpUnlock + antiTheft5m setters update state', () async {
      SharedPreferences.setMockInitialValues({});
      final controller = TestBleController(const BleState(phase: BlePhase.idle));
      final container = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => controller)],
      );
      addTearDown(container.dispose);
      final notifier = container.read(bleProvider.notifier);
      expect(container.read(bleProvider).walkUpUnlock, isFalse);
      expect(container.read(bleProvider).antiTheft5m, isFalse);
      await notifier.setWalkUpUnlock(true);
      await notifier.setAntiTheft5m(true);
      expect(container.read(bleProvider).walkUpUnlock, isTrue);
      expect(container.read(bleProvider).antiTheft5m, isTrue);
      // Auto-secure flag độc lập, không bị ảnh hưởng
      expect(container.read(bleProvider).autoLockWalkAway, isFalse);
    });

    test('walkUpAutoPowerOn + customizable RSSI ranges update state and persist', () async {
      SharedPreferences.setMockInitialValues({});
      final controller = TestBleController(const BleState(phase: BlePhase.idle));
      final container = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => controller)],
      );
      addTearDown(container.dispose);
      final notifier = container.read(bleProvider.notifier);

      expect(container.read(bleProvider).walkUpAutoPowerOn, isFalse);
      expect(container.read(bleProvider).walkUpRssiThreshold, isNull);
      expect(container.read(bleProvider).autoLockRssiThreshold, isNull);

      await notifier.setWalkUpAutoPowerOn(true);
      expect(container.read(bleProvider).walkUpAutoPowerOn, isTrue);

      await notifier.setWalkUpRssiThreshold(-50.0);
      expect(container.read(bleProvider).walkUpRssiThreshold, -50.0);

      await notifier.setAutoLockRssiThreshold(-88.5);
      expect(container.read(bleProvider).autoLockRssiThreshold, -88.5);
      expect(container.read(bleProvider).autoLockDistance, 2); // Xa
    });
  });

  group('Immobilizer Lock Logic Tests', () {
    test('setImmobilizerLocked(true/false) updates state on supported model when stationary', () async {
      final controller = TestBleController(
        const BleState(
          phase: BlePhase.idle,
          bikeModel: BikeModel.qtS1,
          isLocked: false,
        ),
      );
      final container = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => controller)],
      );
      addTearDown(container.dispose);

      final notifier = container.read(bleProvider.notifier);
      await notifier.setImmobilizerLocked(true);
      expect(container.read(bleProvider).isLocked, isTrue);

      await notifier.setImmobilizerLocked(false);
      expect(container.read(bleProvider).isLocked, isFalse);
    });

    test('setImmobilizerLocked(true) is rejected when bike is moving (speed > 0.5 km/h)', () async {
      final movingTelemetry = BikeLogMsg()..speed = 25.5;
      final controller = TestBleController(
        BleState(
          phase: BlePhase.connected,
          bikeModel: BikeModel.qtS1,
          lastTelemetry: movingTelemetry,
          isLocked: false,
        ),
      );
      final container = ProviderContainer(
        overrides: [bleProvider.overrideWith(() => controller)],
      );
      addTearDown(container.dispose);

      final notifier = container.read(bleProvider.notifier);
      final msg = await notifier.setImmobilizerLocked(true);
      expect(msg, contains('CẢNH BÁO'));
      expect(container.read(bleProvider).isLocked, isFalse);
    });

    test('setImmobilizerLocked is rejected on Weaver models (W200 / W200B / W++)', () async {
      for (final weaverModel in const [BikeModel.w200, BikeModel.w200b, BikeModel.wPlus]) {
        expect(weaverModel.supportsImmobilizerLock, isFalse);
        final controller = TestBleController(
          BleState(
            phase: BlePhase.connected,
            bikeModel: weaverModel,
            isLocked: false,
          ),
        );
        final container = ProviderContainer(
          overrides: [bleProvider.overrideWith(() => controller)],
        );
        addTearDown(container.dispose);

        final msg = await container.read(bleProvider.notifier).setImmobilizerLocked(true);
        expect(msg.toLowerCase(), contains('không hỗ trợ'));
        expect(container.read(bleProvider).isLocked, isFalse);
      }
    });
  });

  group('MyBikeScreen Immobilizer & Model Gating UI Tests', () {
    testWidgets('MyBikeScreen displays accurate Immobilizer copy (never "Khóa Cổ") and dynamic maxRangeKm', (tester) async {
      final controller = TestBleController(
        const BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Quantum S3',
          bikeModel: BikeModel.qtS3,
          isLocked: false,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: MyBikeScreen()),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);

      // Không bao giờ dùng copy sai "Khóa Cổ" hay "chốt cổ"
      expect(find.textContaining('Khóa Cổ'), findsNothing);
      expect(find.textContaining('chốt cổ'), findsNothing);

      // Copy chuẩn Immobilizer
      expect(find.text('Khóa Chống Trộm'), findsOneWidget);
      expect(find.text('Tìm Xe'), findsOneWidget);
      expect(find.text('Đồng bộ giờ'), findsOneWidget);

      // Quãng đường tối đa theo model động (không hardcode 270 km cho S3)
      expect(find.text('${BikeModel.qtS3.maxRangeKm} km Max'), findsOneWidget);
      expect(find.textContaining('không hỗ trợ trên dòng Weaver'), findsNothing);

      // Nhấn nút Khóa Chống Trộm mở hộp thoại xác nhận với copy Immobilizer chuẩn
      await tester.tap(find.text('Khóa Chống Trộm'));
      await tester.pumpAndSettle();
      expect(find.text('Khóa Chống Trộm (Immobilizer)'), findsOneWidget);
      expect(find.textContaining('khóa động cơ điện tử'), findsOneWidget);
      expect(find.textContaining('chốt cổ'), findsNothing);
    });

    testWidgets('MyBikeScreen gates Immobilizer on Weaver models with clear unsupported note', (tester) async {
      final controller = TestBleController(
        const BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Weaver 200',
          bikeModel: BikeModel.w200,
          isLocked: false,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: MyBikeScreen()),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);

      // Hiện ghi chú rõ ràng không hỗ trợ trên dòng Weaver
      expect(find.textContaining('không hỗ trợ trên dòng Weaver'), findsOneWidget);
      expect(find.text('${BikeModel.w200.maxRangeKm} km Max'), findsOneWidget);

      // Chạm nút Chống Trộm không mở dialog khóa
      await tester.tap(find.text('Chống Trộm'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('MyBikeScreen shows locked badge and unlock button when isLocked is true', (tester) async {
      final controller = TestBleController(
        const BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Quantum S1',
          bikeModel: BikeModel.qtS1,
          isLocked: true,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: MyBikeScreen()),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Đang khóa an toàn'), findsWidgets);
      expect(find.text('Mở Khóa'), findsOneWidget);
    });
  });

  group('MyBikeScreen Remote Sheet & Dashboard Night Cockpit Tests', () {
    testWidgets('MyBikeScreen remote controls sheet removes 60 km/h and Grab toggles', (tester) async {
      tester.view.physicalSize = const Size(800 * 2.0, 900 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = TestBleController(
        const BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Quantum S',
          bikeModel: BikeModel.qtS1,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: MyBikeScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final sheetTrigger = find.text('Cài đặt nhanh & Chống trộm');
      await tester.scrollUntilVisible(sheetTrigger, 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(sheetTrigger);
      await tester.pumpAndSettle();

      expect(find.text('AN TOÀN & KHÓA XE'), findsOneWidget);
      expect(find.text('TỰ ĐỘNG KẾT NỐI & QUÉT XE'), findsOneWidget);
      expect(find.text('VẬN HÀNH & TỐC ĐỘ'), findsNothing);
      expect(find.text('Giới hạn tốc độ 60 km/h'), findsNothing);
      expect(find.text('Chế độ Grab (Ga êm)'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('DashboardScreen toggles Adaptive Night Cockpit mode and persists preference', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390 * 2.0, 844 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      final controller = TestBleController(
        const BleState(
          phase: BlePhase.connected,
          bikeName: 'Dat Bike Quantum S1',
          bikeModel: BikeModel.qtS1,
          firmwareVersion: '1.15.0',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: DashboardScreen()),
        ),
      );
      await tester.pumpAndSettle();

      final toggleBtn = find.byTooltip('Chế độ Taplo Đêm / Sáng');
      expect(toggleBtn, findsOneWidget);

      AnimatedContainer rootBg = tester.widget<AnimatedContainer>(find.byType(AnimatedContainer).first);
      expect((rootBg.decoration as BoxDecoration).color, AppColors.bg);

      await tester.tap(toggleBtn);
      await tester.pumpAndSettle();

      rootBg = tester.widget<AnimatedContainer>(find.byType(AnimatedContainer).first);
      expect((rootBg.decoration as BoxDecoration).color, const Color(0xFF0B1120));
      expect(find.text('CHUYẾN ĐI (TRIP A)'), findsOneWidget);
      expect(find.text('SỨC KHỎE & MÃ LỖI'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('dashboard_night_taplo_mode'), isTrue);
    });
  });
}
