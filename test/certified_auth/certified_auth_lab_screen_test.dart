import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_logger.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_models.dart';
import 'package:mybike_app/core/certified_auth/certified_ble_session.dart';
import 'package:mybike_app/core/certified_auth/hardware_key_channel.dart';
import 'package:mybike_app/core/certified_auth/vms_attest_client.dart';
import 'package:mybike_app/features/certified_auth_lab/certified_auth_lab_screen.dart';
import 'package:mybike_app/features/profile/profile_screen.dart';
import 'package:mybike_app/ui/app_theme.dart';

class _TestBleController extends BleController {
  _TestBleController(this.initialState);
  final BleState initialState;

  @override
  BleState build() => initialState;
}

class _FakeHardwareKeyService implements HardwareKeyService {
  bool exists = true;

  static Uint8List _sampleSpkiBytes() {
    final out = Uint8List(91);
    out.setRange(0, kP256SpkiPrefix.length, kP256SpkiPrefix);
    out[kP256SpkiPrefix.length] = 0x04;
    for (var i = kP256SpkiPrefix.length + 1; i < 91; i++) {
      out[i] = (i * 7) & 0xFF;
    }
    return out;
  }

  static final String _spkiBase64 = base64Encode(_sampleSpkiBytes());
  static final String _uncompressedHex = bytesToHex(
    _sampleSpkiBytes().sublist(kP256SpkiPrefix.length),
  );

  @override
  Future<HardwareKeyInfo> generateKey({
    String alias = kDefaultCertifiedKeyAlias,
    Uint8List? challenge,
    String? challengeBase64,
  }) async {
    exists = true;
    return HardwareKeyInfo(
      exists: true,
      alias: alias,
      publicKeySpkiBase64: _spkiBase64,
      publicKeyUncompressedHex: _uncompressedHex,
      certChainBase64: const <String>['MIIBfakeCert1', 'MIIBfakeCert2'],
      securityLevel: 'STRONGBOX',
      created: true,
    );
  }

  @override
  Future<HardwareKeyInfo> getKeyInfo({
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    if (!exists) {
      return HardwareKeyInfo(exists: false, alias: alias);
    }
    return HardwareKeyInfo(
      exists: true,
      alias: alias,
      publicKeySpkiBase64: _spkiBase64,
      publicKeyUncompressedHex: _uncompressedHex,
      certChainBase64: const <String>['MIIBfakeCert1'],
      securityLevel: 'TEE',
    );
  }

  @override
  Future<HardwareSignature> signPayload({
    required Uint8List payload,
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    // Valid minimal DER SEQUENCE { INTEGER 1, INTEGER 2 }
    final derBytes = Uint8List.fromList(<int>[
      0x30, 0x06,
      0x02, 0x01, 0x01,
      0x02, 0x01, 0x02,
    ]);
    final raw64 = derSignatureToRaw64(derBytes);
    return HardwareSignature(
      derSignatureBase64: base64Encode(derBytes),
      rawSignature64Base64: base64Encode(raw64),
      rawSignature64Hex: bytesToHex(raw64),
    );
  }

  @override
  Future<bool> deleteKey({String alias = kDefaultCertifiedKeyAlias}) async {
    final had = exists;
    exists = false;
    return had;
  }
}

class _FakeCertifiedBleTransport implements CertifiedBleTransport {
  @override
  String get deviceId => 'AA:BB:CC:DD:EE:FF';

  @override
  String get deviceName => 'DatBike Quantum Test';

  @override
  int get mtu => 247;

  @override
  bool hasCharacteristic(String uuid) {
    final lower = uuid.toLowerCase();
    return lower == CertifiedGatt.firmwareVersionChar ||
        lower == CertifiedGatt.ownerChar ||
        lower == CertifiedGatt.certifiedAuthorizationChar;
  }

  @override
  bool hasService(String serviceUuid) =>
      serviceUuid.toLowerCase() == CertifiedGatt.fastOtaService;

  @override
  List<String> characteristicProperties(String uuid) =>
      const <String>['read', 'write'];

  @override
  Map<String, List<String>> listCharacteristics() => <String, List<String>>{
        CertifiedGatt.firmwareVersionChar: const <String>['read'],
        CertifiedGatt.ownerChar: const <String>['read', 'write'],
        CertifiedGatt.certifiedAuthorizationChar: const <String>[
          'read',
          'write',
        ],
      };

  @override
  Future<Uint8List> readCharacteristic(String uuid) async {
    if (uuid.toLowerCase() == CertifiedGatt.firmwareVersionChar) {
      return Uint8List.fromList(utf8.encode('1.15.1'));
    }
    return Uint8List(0);
  }

  @override
  Future<void> writeCharacteristic(
    String uuid,
    Uint8List value, {
    bool withoutResponse = false,
  }) async {}
}

void _setTallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(420 * 2.0, 900 * 2.0);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Widget buildLabApp({
    required CertifiedAuthLogger logger,
    required HardwareKeyService keyService,
    required VmsAttestClient vmsClient,
    CertifiedBleSession? bleSession,
    BleState bleState = const BleState(
      phase: BlePhase.idle,
      firmwareVersion: '1.15.1',
    ),
  }) {
    return ProviderScope(
      overrides: [
        bleProvider.overrideWith(() => _TestBleController(bleState)),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: CertifiedAuthLabScreen(
          hardwareKeyService: keyService,
          vmsAttestClient: vmsClient,
          bleSession: bleSession,
          logger: logger,
        ),
      ),
    );
  }

  testWidgets('renders informational banner and all 4 diagnostic sections',
      (tester) async {
    _setTallViewport(tester);
    final logger = CertifiedAuthLogger(enableFilePersistence: false);
    addTearDown(logger.dispose);
    final keyService = _FakeHardwareKeyService();
    final mockHttp = MockClient((_) async => http.Response('{}', 200));
    final vmsClient = VmsAttestClient(
      httpClient: mockHttp,
      hardwareKeyService: keyService,
      logger: logger,
    );

    await tester.pumpWidget(
      buildLabApp(
        logger: logger,
        keyService: keyService,
        vmsClient: vmsClient,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Phòng thí nghiệm chẩn đoán cô lập v1.15.1'),
        findsOneWidget);
    expect(find.textContaining('vn.mybike.mybike_app'), findsOneWidget);

    expect(find.byKey(const ValueKey('section_keystore')), findsOneWidget);
    expect(find.byKey(const ValueKey('section_vms')), findsOneWidget);
    expect(find.byKey(const ValueKey('section_ble')), findsOneWidget);
    expect(find.byKey(const ValueKey('section_logs')), findsOneWidget);

    expect(find.text('1. Khóa phần cứng P-256 (Android Keystore)'),
        findsOneWidget);
    expect(find.text('2. Đăng ký & Xác thực VMS (vms.dat.bike)'),
        findsOneWidget);
    expect(find.text('3. Xác thực BLE v1.15.1 (Certified / Limited Mode)'),
        findsOneWidget);
    expect(find.text('4. Nhật ký chi tiết (Live Log Console)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'runs mocked VMS step, displays logs live, filters categories, and clears logs',
      (tester) async {
    _setTallViewport(tester);
    final logger = CertifiedAuthLogger(enableFilePersistence: false);
    addTearDown(logger.dispose);
    final keyService = _FakeHardwareKeyService();
    final nonce32 = base64UrlEncode(List<int>.generate(32, (i) => i + 1))
        .replaceAll('=', '');

    final mockHttp = MockClient((request) async {
      if (request.url.path.endsWith('/attest/nonce')) {
        return http.Response(
          jsonEncode(<String, dynamic>{'nonce': nonce32}),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      if (request.url.path.endsWith('/attest/register')) {
        return http.Response(
          jsonEncode(<String, dynamic>{'error': 'device_integrity_failed'}),
          403,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      return http.Response('{"error":"not_found"}', 404);
    });

    final vmsClient = VmsAttestClient(
      httpClient: mockHttp,
      hardwareKeyService: keyService,
      logger: logger,
    );
    final bleSession = CertifiedBleSession(
      transport: _FakeCertifiedBleTransport(),
      hardwareKeyService: keyService,
      logger: logger,
    );

    await tester.pumpWidget(
      buildLabApp(
        logger: logger,
        keyService: keyService,
        vmsClient: vmsClient,
        bleSession: bleSession,
      ),
    );
    await tester.pumpAndSettle();

    // 1) Run Keystore sign test -> produces KEYSTORE log & shows DER/raw 64B hex
    final signBtn = find.byKey(const ValueKey('btn_keystore_sign'));
    await tester.ensureVisible(signBtn);
    await tester.tap(signBtn);
    await tester.pumpAndSettle();
    expect(find.text('Kết quả ký thử ECDSA P-256'), findsOneWidget);
    expect(find.text('keystore_test_sign'), findsOneWidget);

    // 2) Run VMS POST /attest/register -> fetches nonce (200) + register (403 device_integrity_failed)
    final registerBtn = find.byKey(const ValueKey('btn_vms_register'));
    await tester.ensureVisible(registerBtn);
    await tester.tap(registerBtn);
    await tester.pumpAndSettle();
    expect(find.textContaining('DEVICE_INTEGRITY_FAILED'), findsWidgets);
    expect(find.text('vms_attest_nonce'), findsWidgets);
    expect(find.text('vms_attest_register'), findsWidgets);

    // 3) Run BLE Inspect -> produces BLE log
    final bleInspectBtn = find.byKey(const ValueKey('btn_ble_inspect'));
    await tester.ensureVisible(bleInspectBtn);
    await tester.tap(bleInspectBtn);
    await tester.pumpAndSettle();
    expect(find.text('ble_inspect_protocol'), findsWidgets);

    // 3b) Enter invalid Base64 cert & tap Full Mode -> produces ERROR log
    final certField = find.widgetWithText(
      TextField,
      'Phone Certificate (Base64 139B / 155B)',
    );
    await tester.ensureVisible(certField);
    await tester.enterText(certField, '!!!not-valid-base64!!!');
    final bleFullBtn = find.byKey(const ValueKey('btn_ble_full'));
    await tester.ensureVisible(bleFullBtn);
    await tester.tap(bleFullBtn);
    await tester.pumpAndSettle();
    expect(find.text('ble_full_mode_auth'), findsOneWidget);

    // 4) Filter by KEYSTORE -> hides BLE and VMS step names
    final keystoreFilter = find.byKey(const ValueKey('filter_keystore'));
    await tester.ensureVisible(keystoreFilter);
    await tester.tap(keystoreFilter);
    await tester.pumpAndSettle();
    expect(find.text('keystore_test_sign'), findsOneWidget);
    expect(find.text('ble_inspect_protocol'), findsNothing);

    // Tap the keystore log tile to expand JSON/hex details
    await tester.tap(find.text('keystore_test_sign'));
    await tester.pumpAndSettle();
    expect(find.textContaining('rawSignature64Hex'), findsOneWidget);

    // 5) Filter by VMS -> shows VMS logs, hides KEYSTORE sign test
    final vmsFilter = find.byKey(const ValueKey('filter_vms'));
    await tester.ensureVisible(vmsFilter);
    await tester.tap(vmsFilter);
    await tester.pumpAndSettle();
    expect(find.text('vms_attest_nonce'), findsWidgets);
    expect(find.text('vms_attest_register'), findsWidgets);
    expect(find.text('keystore_test_sign'), findsNothing);

    // 6) Filter by ERROR -> shows ERROR log entry only
    final errorFilter = find.byKey(const ValueKey('filter_error'));
    await tester.ensureVisible(errorFilter);
    await tester.tap(errorFilter);
    await tester.pumpAndSettle();
    expect(find.text('ble_full_mode_auth'), findsOneWidget);
    expect(find.text('keystore_test_sign'), findsNothing);

    // 7) Filter back to ALL, then tap Clear -> empties log console
    final allFilter = find.byKey(const ValueKey('filter_all'));
    await tester.ensureVisible(allFilter);
    await tester.tap(allFilter);
    await tester.pumpAndSettle();
    expect(logger.entries, isNotEmpty);

    final clearBtn = find.byKey(const ValueKey('btn_logs_clear'));
    await tester.ensureVisible(clearBtn);
    await tester.tap(clearBtn);
    await tester.pumpAndSettle();

    expect(logger.entries, isEmpty);
    expect(
      find.text(
        'Chưa có nhật ký. Hãy chạy một thao tác Keystore, VMS hoặc BLE ở trên.',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('ProfileScreen menu entry navigates to /certified-auth-lab',
      (tester) async {
    _setTallViewport(tester);
    var navigatedToLab = false;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleProvider.overrideWith(
            () => _TestBleController(const BleState(phase: BlePhase.idle)),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          routes: {
            '/': (_) => const ProfileScreen(),
            '/certified-auth-lab': (_) {
              navigatedToLab = true;
              return const Scaffold(body: Text('LAB_ROUTE_OPENED'));
            },
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final menuRow = find.text('Xác thực v1.15.1 & Đăng ký VMS (Lab)');
    await tester.ensureVisible(menuRow);
    expect(menuRow, findsOneWidget);

    await tester.tap(menuRow);
    await tester.pumpAndSettle();

    expect(navigatedToLab, isTrue);
    expect(find.text('LAB_ROUTE_OPENED'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
