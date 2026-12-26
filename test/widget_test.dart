import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/ble/gatt.dart';
import 'package:mybike_app/features/scan/connecting_screen.dart';
import 'package:mybike_app/features/scan/scan_screen.dart';
import 'package:mybike_app/main.dart';

class _ConnectingTestBleController extends BleController {
  final BleState _initial;
  final BleState _afterConnect;
  _ConnectingTestBleController(this._initial, this._afterConnect);

  @override
  BleState build() => _initial;

  @override
  Future<void> connect(BluetoothDevice device, {String? name}) async {
    state = _afterConnect;
  }
}

void main() {
  testWidgets('MyBikeApp loads smoke test and omits removed /lab route', (WidgetTester tester) async {
    await tester.pumpWidget(const ProviderScope(child: MyBikeApp()));
    expect(find.byType(MyBikeApp), findsOneWidget);

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.routes?.containsKey('/lab'), isFalse);
    expect(app.routes?.containsKey('/settings'), isTrue);
    expect(app.routes?.containsKey('/garage'), isTrue);
  });

  group('ScanScreen BLE filter accuracy', () {
    test('isDatBikeName matches real Dat Bike model prefixes and names', () {
      const validNames = [
        'dat.bik3',
        'Dat Bike Quantum S1',
        'DatBike',
        'Weaver 200',
        'W200',
        'W200B',
        'W++',
        'QT_S1',
        'QT_S2_3kw',
        'QT_S3',
        'ERA_E1',
        'ERA_E2',
        'Era-E1',
        'DB-Quantum',
      ];
      for (final name in validNames) {
        expect(ScanScreen.isDatBikeName(name), isTrue, reason: 'Expected match for "$name"');
      }
    });

    test('isDatBikeName rejects false-positive substrings (stitch, kinetic, loose era)', () {
      const invalidNames = [
        '',
        '   ',
        'Stitch Sensor',
        'Kinetic Watch',
        'Camera Pro',
        'General BLE Device',
        'Opera Speaker',
        'ERA',
        'Theragun Mini',
        'HM-10',
      ];
      for (final name in invalidNames) {
        expect(ScanScreen.isDatBikeName(name), isFalse, reason: 'Expected rejection for "$name"');
      }
    });

    test('hasDatBikeAdvertisedUuid matches only Gatt.advertisedServiceUuids and rejects ffe0', () {
      expect(
        ScanScreen.hasDatBikeAdvertisedUuid([Guid(Gatt.authService)]),
        isTrue,
      );
      expect(
        ScanScreen.hasDatBikeAdvertisedUuid([Guid(Gatt.infoService)]),
        isTrue,
      );
      expect(
        ScanScreen.hasDatBikeAdvertisedUuid([Guid('0000ffe0-0000-1000-8000-00805f9b34fb')]),
        isFalse,
      );
      expect(
        ScanScreen.hasDatBikeAdvertisedUuid([Guid('ffe0')]),
        isFalse,
      );
    });
  });

  group('ConnectingScreen pairing/auth feedback', () {
    testWidgets('shows detected firmwareVersion and unsupported FW 1.16+ token guidance', (tester) async {
      final controller = _ConnectingTestBleController(
        const BleState(phase: BlePhase.connecting, bikeName: 'Dat Bike Quantum S1'),
        const BleState(
          phase: BlePhase.disconnected,
          bikeName: 'Dat Bike Quantum S1',
          firmwareVersion: '1.16.0',
          message: 'Unsupported firmware 1.16.0: cần nhập Custom Pairing Token',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: MaterialApp(
            onGenerateRoute: (settings) => MaterialPageRoute(
              settings: RouteSettings(
                name: '/connecting',
                arguments: {
                  'device': BluetoothDevice.fromId('AA:BB:CC:11:22:33'),
                  'bikeName': 'Dat Bike Quantum S1',
                },
              ),
              builder: (_) => const ConnectingScreen(),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('FIRMWARE V1.16.0'), findsOneWidget);
      expect(find.text('FIRMWARE CHƯA CÓ PAIRING TOKEN MẶC ĐỊNH'), findsOneWidget);
      expect(find.text('NHẬP CUSTOM PAIRING TOKEN'), findsOneWidget);
    });

    testWidgets('shows NFC unlock hint on first-time pairing failure', (tester) async {
      final controller = _ConnectingTestBleController(
        const BleState(phase: BlePhase.connecting, bikeName: 'Dat Bike Quantum S1'),
        const BleState(
          phase: BlePhase.disconnected,
          bikeName: 'Dat Bike Quantum S1',
          firmwareVersion: '1.15.0',
          message: 'Ghép đôi lần đầu thất bại — cần quẹt thẻ NFC mở khóa xe',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [bleProvider.overrideWith(() => controller)],
          child: MaterialApp(
            onGenerateRoute: (settings) => MaterialPageRoute(
              settings: RouteSettings(
                name: '/connecting',
                arguments: {
                  'device': BluetoothDevice.fromId('AA:BB:CC:11:22:33'),
                  'bikeName': 'Dat Bike Quantum S1',
                },
              ),
              builder: (_) => const ConnectingScreen(),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('FIRMWARE V1.15.0'), findsOneWidget);
      expect(find.text('CẦN QUẸT THẺ NFC ĐỂ GHÉP ĐÔI LẦN ĐẦU'), findsOneWidget);
      expect(find.text('THỬ LẠI'), findsOneWidget);
    });
  });
}
