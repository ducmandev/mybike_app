import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mybike_app/core/ble/ble_controller.dart';
import 'package:mybike_app/core/ota/ota_models.dart';
import 'package:mybike_app/core/ota/ota_service.dart';
import 'package:mybike_app/core/ota/ota_uploader.dart';
import 'package:mybike_app/features/ota/ota_screen.dart';
import 'package:mybike_app/features/profile/profile_screen.dart';
import 'package:mybike_app/ui/app_theme.dart';

class _FakeOtaBleTransport implements OtaBleTransport {
  @override
  bool isConnected;
  @override
  bool isAuthenticated;
  @override
  BikeModel bikeModel;
  @override
  String? firmwareVersion;
  @override
  double currentSpeedKmh;
  @override
  int? batterySocPct;
  @override
  bool isCharging;

  BikeMemoryInfo? memoryInfo;
  Map<int, String> boardHashSlots;
  bool isNimble;
  int otaStatus;

  final List<String> startedChars = [];
  final List<Uint8List> writtenChunks = [];

  _FakeOtaBleTransport({
    this.isConnected = true,
    this.isAuthenticated = true,
    this.bikeModel = BikeModel.qtS1,
    this.currentSpeedKmh = 0.0,
    this.batterySocPct = 75,
    this.isCharging = false,
    this.memoryInfo = const BikeMemoryInfo(
      totalBytes: 200000,
      freeBytes: 48000,
      minFreeBytes: 32000,
      largestFreeBlockBytes: 24000,
    ),
  })  : firmwareVersion = '1.14.0',
        boardHashSlots = const {
          0: '1adadba',
          1: '',
          2: '8c02b07',
          3: '896e9a7',
        },
        isNimble = true,
        otaStatus = 0;

  @override
  Future<void> pausePollingForOta() async {}

  @override
  Future<void> resumePollingAfterOta() async {}

  @override
  Future<void> requestOtaConnectionPriority(bool high) async {}

  @override
  Future<BikeMemoryInfo?> readMemoryInfo() async => memoryInfo;

  @override
  Future<bool> readOtaStackIsNimble() async => isNimble;

  @override
  Future<int> readOtaStatus(String charUuid) async => otaStatus;

  @override
  Future<void> writeOtaStart(String charUuid) async {
    startedChars.add(charUuid);
    otaStatus = 1;
  }

  @override
  Future<void> writeOtaRawChunk(String charUuid, Uint8List data) async {
    writtenChunks.add(data);
    if (data.length == 7 && String.fromCharCodes(data) == 'END_OTA') {
      otaStatus = 0;
    }
  }

  @override
  Future<Map<int, String>> readBoardHashSlots() async => boardHashSlots;

  @override
  Future<bool> ensureOtaAuthenticated({int maxAttempts = 40}) async =>
      isConnected && isAuthenticated;
}

class _FakeOtaService extends OtaService {
  FirmwareRelease releaseToReturn;
  final List<({bool beta, bool dev})> fetchCalls = [];
  File? downloadedFileToReturn;

  _FakeOtaService({required this.releaseToReturn});

  @override
  Future<FirmwareRelease> fetchLatest({
    bool beta = false,
    bool dev = false,
    String? sessionToken,
    bool allowS3CatalogFallback = true,
  }) async {
    fetchCalls.add((beta: beta, dev: dev));
    return FirmwareRelease(
      version: releaseToReturn.version,
      releaseNote: releaseToReturn.releaseNote,
      isBeta: beta,
      isDev: dev,
      firmwares: releaseToReturn.firmwares,
      source: releaseToReturn.source,
      sourceNotice: releaseToReturn.sourceNotice,
    );
  }

  @override
  Future<File> downloadBoard(
    BoardFirmware fw, {
    void Function(int received, int total)? onProgress,
  }) async {
    onProgress?.call(128, 128);
    if (downloadedFileToReturn != null) return downloadedFileToReturn!;
    final tmp = File(
      '${Directory.systemTemp.path}/ota_test_${fw.board}_${DateTime.now().microsecondsSinceEpoch}.bin',
    );
    await tmp.writeAsBytes(Uint8List.fromList(List.generate(128, (i) => i % 256)));
    return tmp;
  }
}

class _TestBleController extends BleController {
  final BleState initialState;
  _TestBleController(this.initialState);

  @override
  BleState build() => initialState;

  @override
  Future<void> refreshFwSettings() async {}
}

FirmwareRelease _sampleRelease() {
  return const FirmwareRelease(
    version: '1.15.0',
    releaseNote: 'Cải thiện ổn định BLE Fast OTA và tối ưu hiệu suất BMS.',
    isBeta: false,
    isDev: false,
    firmwares: {
      'vcu': BoardFirmware(
        board: 'vcu',
        target: OtaBoardTarget.vcu,
        location: 'https://example.com/vcu-1.15.0.bin',
        revision: '1.15.0',
        hash: '9999999aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      ),
      'mainPcb': BoardFirmware(
        board: 'mainPcb',
        target: OtaBoardTarget.mainPcb,
        location: 'https://example.com/mainPcb-1.15.0.bin',
        revision: '1.15.0',
        hash: '8888888bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      ),
      'lcd': BoardFirmware(
        board: 'lcd',
        target: OtaBoardTarget.frontPcb,
        location: 'https://example.com/lcd-1.15.0.bin',
        revision: '1.15.0',
        hash: '7777777ccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
      ),
      'bms': BoardFirmware(
        board: 'bms',
        target: OtaBoardTarget.bms,
        location: 'https://example.com/bms-1.15.0.bin',
        revision: '1.15.0',
        hash: '8c02b07ddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
      ),
      'controller': BoardFirmware(
        board: 'controller',
        target: OtaBoardTarget.controller,
        location: 'https://example.com/controller-1.15.0.zip',
        revision: '1.15.0',
        hash: '6666666eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
      ),
      'pcu': BoardFirmware(
        board: 'pcu',
        target: OtaBoardTarget.pcu,
        location: 'https://example.com/pcu-1.15.0.zip',
        revision: '1.15.0',
        hash: '5555555fffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
      ),
    },
  );
}

void _setPhoneViewport(WidgetTester tester, {double width = 360, double height = 780}) {
  tester.view.physicalSize = Size(width * 2.0, height * 2.0);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

class _InMemoryOtaUploader extends OtaUploader {
  _InMemoryOtaUploader({required super.transport, required super.otaService})
      : super(postStartDelay: Duration.zero, hashPollInterval: Duration.zero);

  @override
  Future<void> uploadLocalFile({
    required File file,
    required OtaBoardTarget target,
    String? expectedBinHash64,
    void Function(OtaUploadProgress)? onProgress,
  }) async {
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.startingOta,
        currentBoard: target,
        boardIndex: 1,
        totalBoards: 1,
        progress: 0.2,
        bytesSent: 0,
        totalBytes: 64,
        message: 'Đang khởi tạo OTA cho ${target.displayName}...',
      ),
    );
    await transport.writeOtaStart(target.otaCharUuid);
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.transferring,
        currentBoard: target,
        boardIndex: 1,
        totalBoards: 1,
        progress: 0.75,
        bytesSent: 48,
        totalBytes: 64,
        bytesPerSecond: 12288,
        message: 'Đang truyền dữ liệu ${target.displayName}...',
      ),
    );
    await transport.writeOtaRawChunk(
      target.otaCharUuid,
      Uint8List.fromList([0xCC, 0x00, 0x00, 0x40, 0x12, 0x34]),
    );
    await transport.writeOtaRawChunk(
      target.otaCharUuid,
      Uint8List.fromList('END_OTA'.codeUnits),
    );
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.completed,
        currentBoard: target,
        boardIndex: 1,
        totalBoards: 1,
        progress: 1.0,
        bytesSent: 64,
        totalBytes: 64,
        bytesPerSecond: 12288,
        message: 'Đã nạp xong ${target.displayName}!',
      ),
    );
  }
}

class _RecordingLocalUploader extends OtaUploader {
  final void Function(OtaBoardTarget target) onUploadLocal;

  _RecordingLocalUploader({
    required super.transport,
    required super.otaService,
    required this.onUploadLocal,
  }) : super(postStartDelay: Duration.zero, hashPollInterval: Duration.zero);

  @override
  Future<void> uploadLocalFile({
    required File file,
    required OtaBoardTarget target,
    String? expectedBinHash64,
    void Function(OtaUploadProgress)? onProgress,
  }) async {
    onUploadLocal(target);
    onProgress?.call(
      OtaUploadProgress(
        stage: OtaStage.completed,
        currentBoard: target,
        boardIndex: 1,
        totalBoards: 1,
        progress: 1.0,
        bytesSent: 64,
        totalBytes: 64,
        message: 'Done',
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('OtaScreen Cloud & Local Tabs and Responsive Layout', () {
    testWidgets('switches between Cloud and Local tabs and checks Beta channel cleanly at 320dp', (tester) async {
      _setPhoneViewport(tester, width: 320, height: 700);
      final transport = _FakeOtaBleTransport(bikeModel: BikeModel.qtS1);
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(otaService: service, transport: transport),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Header displays bike model, firmware version, and safety pills
      expect(find.text('Dat Bike Quantum S1'), findsOneWidget);
      expect(find.text('Firmware: 1.14.0'), findsOneWidget);
      expect(find.text('Xe dừng (0 km/h)'), findsOneWidget);
      expect(find.text('Đã rút sạc'), findsOneWidget);
      expect(find.text('Pin 75% (≥ 20%)'), findsOneWidget);
      expect(find.textContaining('RAM ECU'), findsOneWidget);

      // Select Beta channel and fetch release
      await tester.drag(find.byType(ListView).first, const Offset(0, -250));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Beta'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Beta'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();

      expect(service.fetchCalls.last, (beta: true, dev: false));
      await tester.scrollUntilVisible(
        find.text('Phiên bản v1.15.0'),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Phiên bản v1.15.0'), findsOneWidget);
      expect(find.textContaining('Cải thiện ổn định BLE Fast OTA'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Động cơ (VESC)'),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      // BMS matches installed hash 8c02b07 -> Đã mới nhất; VCU & Controller differ -> Cần cập nhật
      expect(find.text('Đã mới nhất'), findsOneWidget);
      expect(find.text('Cần cập nhật'), findsNWidgets(2));

      // Switch to Local tab and pick a .zip controller file (also verify dark theme)
      final tmpZip = File(
        '${Directory.systemTemp.path}/controller-1.15.0-test.zip',
      );
      tmpZip.writeAsBytesSync(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]));
      addTearDown(() {
        if (tmpZip.existsSync()) tmpZip.deleteSync();
      });

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('dark_local_scope'),
          child: MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: OtaScreen(
              otaService: service,
              transport: transport,
              filePickerOverride: () async => tmpZip,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('File cục bộ (.bin/.zip)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('File cục bộ (.bin/.zip)'));
      await tester.pumpAndSettle();
      expect(find.text('Chọn file firmware (.bin / .zip)'), findsOneWidget);

      await tester.ensureVisible(find.text('Chọn file firmware (.bin / .zip)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chọn file firmware (.bin / .zip)'));
      await tester.pumpAndSettle();

      expect(find.text('controller-1.15.0-test.zip'), findsOneWidget);
      expect(
        find.text('.zip heatshrink (gửi nguyên bản, không giải nén)'),
        findsOneWidget,
      );
      expect(find.text('Tự nhận diện: Động cơ (VESC)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('local flash shows confirmation dialog, uploads over BLE, and shows reboot hint for VCU', (tester) async {
      _setPhoneViewport(tester);
      final transport = _FakeOtaBleTransport(bikeModel: BikeModel.qtS1);
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());
      final tmpBin = File(
        '${Directory.systemTemp.path}/vcu-1.15.0-test.bin',
      );
      tmpBin.writeAsBytesSync(Uint8List.fromList(List.generate(64, (i) => i)));
      addTearDown(() {
        if (tmpBin.existsSync()) tmpBin.deleteSync();
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(
              otaService: service,
              transport: transport,
              filePickerOverride: () async => tmpBin,
              uploaderFactory: (t, s) => _InMemoryOtaUploader(
                transport: t,
                otaService: s,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('File cục bộ (.bin/.zip)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('File cục bộ (.bin/.zip)'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Chọn file firmware (.bin / .zip)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chọn file firmware (.bin / .zip)'));
      await tester.pumpAndSettle();

      expect(find.text('Tự nhận diện: VCU (Trung tâm)'), findsOneWidget);

      final flashBtn = find.text('Nạp file này qua BLE');
      await tester.drag(find.byType(ListView).first, const Offset(0, -350));
      await tester.pumpAndSettle();
      await tester.ensureVisible(flashBtn);
      await tester.pumpAndSettle();
      await tester.tap(flashBtn);
      await tester.pumpAndSettle();

      // Safety confirmation dialog must appear
      expect(find.text('Xác nhận nạp file cục bộ'), findsOneWidget);
      expect(find.textContaining('Quên thiết bị'), findsOneWidget);

      await tester.tap(find.text('BẮT ĐẦU NẠP'));
      await tester.pumpAndSettle();

      expect(transport.startedChars, [OtaBoardTarget.vcu.otaCharUuid]);
      expect(transport.writtenChunks, isNotEmpty);
      await tester.drag(find.byType(ListView).first, const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(find.text('Cập nhật firmware thành công'), findsOneWidget);
      expect(find.textContaining('Xe đang khởi động lại'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('OtaScreen Model-Specific Board Filtering', () {
    testWidgets('Quantum S1 shows VCU, BMS, Controller only', (tester) async {
      _setPhoneViewport(tester);
      final transport = _FakeOtaBleTransport(bikeModel: BikeModel.qtS1);
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(otaService: service, transport: transport),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Kiểm tra bản mới'));
      await tester.tap(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Động cơ (VESC)'),
        200,
        scrollable: find.byType(Scrollable).first,
      );

      expect(find.text('VCU (Trung tâm)'), findsOneWidget);
      expect(find.text('Pin (BMS)'), findsOneWidget);
      expect(find.text('Động cơ (VESC)'), findsOneWidget);
      expect(find.text('MainPCB'), findsNothing);
      expect(find.text('Màn hình (LCD)'), findsNothing);
      expect(find.text('PCU'), findsNothing);
    });

    testWidgets('Era E1 shows VCU, BMS, PCU only', (tester) async {
      _setPhoneViewport(tester);
      final transport = _FakeOtaBleTransport(bikeModel: BikeModel.eraE1);
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(otaService: service, transport: transport),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Kiểm tra bản mới'));
      await tester.tap(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('PCU'),
        200,
        scrollable: find.byType(Scrollable).first,
      );

      expect(find.text('VCU (Trung tâm)'), findsOneWidget);
      expect(find.text('Pin (BMS)'), findsOneWidget);
      expect(find.text('PCU'), findsOneWidget);
      expect(find.text('MainPCB'), findsNothing);
      expect(find.text('Màn hình (LCD)'), findsNothing);
      expect(find.text('Động cơ (VESC)'), findsNothing);
    });

    testWidgets('Weaver 200 shows MainPCB only', (tester) async {
      _setPhoneViewport(tester);
      final transport = _FakeOtaBleTransport(bikeModel: BikeModel.w200);
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(otaService: service, transport: transport),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Kiểm tra bản mới'));
      await tester.tap(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('MainPCB'),
        200,
        scrollable: find.byType(Scrollable).first,
      );

      expect(find.text('MainPCB'), findsOneWidget);
      expect(find.text('VCU (Trung tâm)'), findsNothing);
      expect(find.text('Màn hình (LCD)'), findsNothing);
      expect(find.text('Pin (BMS)'), findsNothing);
      expect(find.text('Động cơ (VESC)'), findsNothing);
      expect(find.text('PCU'), findsNothing);
    });
  });

  group('OtaScreen Safety Blockers Display', () {
    testWidgets('shows speed, charging, low RAM blockers and low battery warning and disables flash CTA', (tester) async {
      _setPhoneViewport(tester);
      final transport = _FakeOtaBleTransport(
        bikeModel: BikeModel.qtS1,
        isConnected: true,
        isAuthenticated: true,
        currentSpeedKmh: 18.0,
        isCharging: true,
        batterySocPct: 12,
        memoryInfo: const BikeMemoryInfo(
          totalBytes: 200000,
          freeBytes: 4096,
          minFreeBytes: 2048,
          largestFreeBlockBytes: 2048,
        ),
      );
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(otaService: service, transport: transport),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Đang chạy (18 km/h)'), findsOneWidget);
      expect(find.text('Đang cắm sạc'), findsOneWidget);
      expect(find.text('Pin 12% (< 20%)'), findsOneWidget);
      expect(find.textContaining('RAM thấp'), findsOneWidget);
      // Verify NO duplicate blocker/warning strings after auto preflight refresh
      expect(
        find.textContaining('Xe đang cắm sạc — hãy rút sạc trước khi nâng cấp firmware.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Vui lòng rút sạc khỏi xe trước khi nâng cấp firmware.'),
        findsNothing,
      );
      expect(
        find.textContaining('Pin xe hiện tại 12%'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Dung lượng pin hiện thấp'),
        findsNothing,
      );

      await tester.scrollUntilVisible(
        find.text('Kiểm tra bản mới'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Tải & Nạp Firmware qua BLE'),
        200,
        scrollable: find.byType(Scrollable).first,
      );

      // Primary flash button must be disabled while safety blockers exist
      final flashBtnFinder = find.ancestor(
        of: find.text('Tải & Nạp Firmware qua BLE'),
        matching: find.byType(ElevatedButton),
      );
      expect(flashBtnFinder, findsOneWidget);
      final elevatedBtn = tester.widget<ElevatedButton>(flashBtnFinder);
      expect(elevatedBtn.onPressed, isNull);
    });

    testWidgets('local flash uses displayed effectiveTarget when bikeModel changes after initState', (tester) async {
      _setPhoneViewport(tester);
      // Starts on qtS1 (initState sets _selectedLocalTarget = vcu), then switches to w200
      final transport = _FakeOtaBleTransport(bikeModel: BikeModel.qtS1);
      final service = _FakeOtaService(releaseToReturn: _sampleRelease());
      final tmpBin = File(
        '${Directory.systemTemp.path}/custom_fw_no_prefix.bin',
      );
      tmpBin.writeAsBytesSync(Uint8List.fromList(List.generate(64, (i) => i)));
      addTearDown(() {
        if (tmpBin.existsSync()) tmpBin.deleteSync();
      });

      OtaBoardTarget? flashedTarget;

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(
              otaService: service,
              transport: transport,
              filePickerOverride: () async => tmpBin,
              uploaderFactory: (t, s) => _RecordingLocalUploader(
                transport: t,
                otaService: s,
                onUploadLocal: (target) => flashedTarget = target,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch connected model to w200 (only supports MainPCB, NOT VCU)
      transport.bikeModel = BikeModel.w200;

      await tester.ensureVisible(find.text('File cục bộ (.bin/.zip)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('File cục bộ (.bin/.zip)'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Chọn file firmware (.bin / .zip)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chọn file firmware (.bin / .zip)'));
      await tester.pumpAndSettle();

      expect(find.text('custom_fw_no_prefix.bin → MainPCB'), findsOneWidget);

      final flashBtn = find.text('Nạp file này qua BLE');
      await tester.drag(find.byType(ListView).first, const Offset(0, -350));
      await tester.pumpAndSettle();
      await tester.ensureVisible(flashBtn);
      await tester.pumpAndSettle();
      await tester.tap(flashBtn);
      await tester.pumpAndSettle();

      expect(find.textContaining('→ MainPCB'), findsWidgets);
      await tester.tap(find.text('BẮT ĐẦU NẠP'));
      await tester.pumpAndSettle();

      expect(flashedTarget, OtaBoardTarget.mainPcb);
      expect(tester.takeException(), isNull);
    });
  });

  group('ProfileScreen OTA Navigation Tile', () {
    testWidgets('tapping "Cập nhật Firmware (OTA)" in ProfileScreen navigates to /ota route', (tester) async {
      _setPhoneViewport(tester);
      var pushedOtaRoute = false;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            bleProvider.overrideWith(
              () => _TestBleController(
                const BleState(
                  phase: BlePhase.idle,
                  bikeModel: BikeModel.qtS1,
                  firmwareVersion: '1.15.0',
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            routes: {
              '/': (_) => const ProfileScreen(),
              '/ota': (_) {
                pushedOtaRoute = true;
                return OtaScreen(
                  otaService: _FakeOtaService(releaseToReturn: _sampleRelease()),
                  transport: _FakeOtaBleTransport(isConnected: false, isAuthenticated: false),
                );
              },
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final otaTile = find.text('Cập nhật Firmware (OTA)');
      expect(otaTile, findsOneWidget);
      await tester.ensureVisible(otaTile);
      await tester.tap(otaTile);
      await tester.pumpAndSettle();

      expect(pushedOtaRoute, isTrue);
      expect(find.byType(OtaScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Cloud S3 Fallback Download & Android Scan Throttle Guard', () {
    testWidgets('Cloud S3 fallback notice renders and "Tải về máy" works even when disconnected', (tester) async {
      _setPhoneViewport(tester);
      final transport = _FakeOtaBleTransport(
        isConnected: false,
        isAuthenticated: false,
        bikeModel: BikeModel.qtS1,
      );
      final s3Release = OtaService.officialS3FallbackRelease(beta: false, dev: false);
      final prebuiltFile = File(
        '${Directory.systemTemp.path}/ota_s3_dl_test_${DateTime.now().microsecondsSinceEpoch}.bin',
      )..writeAsBytesSync(Uint8List.fromList(List.generate(128, (i) => i % 256)));
      addTearDown(() {
        if (prebuiltFile.existsSync()) prebuiltFile.deleteSync();
      });
      final service = _FakeOtaService(releaseToReturn: s3Release)
        ..downloadedFileToReturn = prebuiltFile;

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: OtaScreen(otaService: service, transport: transport),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Kiểm tra bản mới'));
      await tester.pumpAndSettle();

      expect(find.textContaining('AWS S3 Dat Bike'), findsOneWidget);
      final downloadBtn = find.text('Tải về máy').first;
      await tester.ensureVisible(downloadBtn);
      await tester.pumpAndSettle();
      await tester.tap(downloadBtn);
      await tester.pumpAndSettle();

      expect(find.text('Đã tải sẵn'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('BleController.tryReserveAndroidScanSlot caps active scans at 3 per 30s', () {
      final container = ProviderContainer(
        overrides: [
          bleProvider.overrideWith(
            () => _TestBleController(const BleState(phase: BlePhase.idle)),
          ),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(bleProvider.notifier);
      final t0 = DateTime(2026, 12, 27, 8, 0, 0);
      expect(ctrl.tryReserveAndroidScanSlot(now: t0), isTrue);
      expect(ctrl.tryReserveAndroidScanSlot(now: t0.add(const Duration(seconds: 5))), isTrue);
      expect(ctrl.tryReserveAndroidScanSlot(now: t0.add(const Duration(seconds: 10))), isTrue);
      // Lần thứ 4 trong vòng 30s phải bị chặn để không chạm Android 5-scan/30s throttle
      expect(ctrl.tryReserveAndroidScanSlot(now: t0.add(const Duration(seconds: 15))), isFalse);
      // Qua mốc 30s kể từ lần đầu -> nhả slot
      expect(ctrl.tryReserveAndroidScanSlot(now: t0.add(const Duration(seconds: 31))), isTrue);
    });
  });
}
