// Kiểm thử toàn diện giao thức BLE Fast OTA của Dat Bike:
// - UUID GATT OTA & MEMORY_INFO_UUID (2c73e84e)
// - Ánh xạ model -> bo mạch (11 biến thể), thứ tự nạp đa ECU, nhận diện tên tệp
// - CRC-16/XMODEM, header 6 byte (0xCC), Raw DEFLATE windowBits=11 (2KB ring buffer)
// - Xác minh SHA-256 gắn đuôi 32 byte ESP-IDF (.bin) & giữ nguyên .zip heatshrink
// - Parser manifest 73d50009 (4-board & 2-board mode)
// - OtaService HTTP lifecycle, tải .bin/.zip, xóa tệp hỏng
// - Protected Write 17B START_OTA frame vector
// - OtaUploader preflight safety, wire sequence, NimBLE/Bluedroid pacing, abort/cleanup,
//   và thứ tự nạp đa ECU kèm hoãn xác minh hash PCU/Controller tới sau FrontPCB.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:mybike_app/core/ble/gatt.dart';
import 'package:mybike_app/core/models/bike_model_profile.dart';
import 'package:mybike_app/core/ota/ota_codec.dart';
import 'package:mybike_app/core/ota/ota_models.dart';
import 'package:mybike_app/core/ota/ota_service.dart';
import 'package:mybike_app/core/ota/ota_uploader.dart';
import 'package:mybike_app/core/session/bike_session_crypto.dart';

/// Tạo ảnh `.bin` giả lập đúng chuẩn ESP-IDF với 32 byte SHA-256 gắn ở cuối.
({Uint8List bytes, String hashHex}) _makeValidEspIdfBin(int bodyLength, {int seed = 42}) {
  final rng = Random(seed);
  final body = Uint8List.fromList(List.generate(bodyLength, (_) => rng.nextInt(256)));
  final digest = sha256.convert(body);
  final full = Uint8List(bodyLength + 32)
    ..setRange(0, bodyLength, body)
    ..setRange(bodyLength, bodyLength + 32, digest.bytes);
  return (bytes: full, hashHex: digest.toString().toLowerCase());
}

/// Tạo dữ liệu ngẫu nhiên khó nén để ép số chunk nén > ngưỡng batch (vd > 50 chunk * 244B).
Uint8List _makeHighEntropyBytes(int length, {int seed = 1337}) {
  final rng = Random(seed);
  return Uint8List.fromList(List.generate(length, (_) => rng.nextInt(256)));
}

class _TrackingClient extends http.BaseClient {
  final http.Client _inner;
  bool closed = false;

  _TrackingClient(this._inner);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closed = true;
    _inner.close();
  }
}

class _RecordedWrite {
  final String charUuid;
  final Uint8List data;
  final bool isProtectedStart;

  _RecordedWrite(this.charUuid, this.data, {this.isProtectedStart = false});
}

class _MockOtaTransport implements OtaBleTransport {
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
  bool isNimble;
  bool ensureAuthResult;

  final List<String> ops = [];
  final List<_RecordedWrite> writes = [];
  final List<bool> priorityCalls = [];
  int pauseCount = 0;
  int resumeCount = 0;

  /// Callback tuỳ chỉnh trả về `otaStatus` theo `(charUuid, readCallIndexForThatChar)`.
  int Function(String charUuid, int readIndex)? onReadStatus;

  /// Callback tuỳ chỉnh trả về manifest slots `0..3` theo `(pollIndex, currentOps)`.
  Map<int, String> Function(int pollIndex)? onReadHashSlots;

  final Map<String, int> _statusReadCounts = {};
  int _hashPollCount = 0;

  _MockOtaTransport({
    this.isConnected = true,
    this.isAuthenticated = true,
    this.bikeModel = BikeModel.qtS1,
    this.firmwareVersion = '1.15.0',
    this.currentSpeedKmh = 0.0,
    this.batterySocPct = 80,
    this.isCharging = false,
    this.memoryInfo = const BikeMemoryInfo(
      totalBytes: 200000,
      freeBytes: 64000,
      minFreeBytes: 40000,
      largestFreeBlockBytes: 32000,
    ),
    this.isNimble = true,
    this.ensureAuthResult = true,
  });

  @override
  Future<void> pausePollingForOta() async {
    pauseCount++;
    ops.add('pausePolling');
  }

  @override
  Future<void> resumePollingAfterOta() async {
    resumeCount++;
    ops.add('resumePolling');
  }

  @override
  Future<void> requestOtaConnectionPriority(bool high) async {
    priorityCalls.add(high);
    ops.add('priority:${high ? 'high' : 'balanced'}');
  }

  @override
  Future<BikeMemoryInfo?> readMemoryInfo() async {
    ops.add('readMemoryInfo');
    return memoryInfo;
  }

  @override
  Future<bool> readOtaStackIsNimble() async {
    ops.add('readStackNimble');
    return isNimble;
  }

  @override
  Future<int> readOtaStatus(String charUuid) async {
    final idx = (_statusReadCounts[charUuid] ?? 0) + 1;
    _statusReadCounts[charUuid] = idx;
    ops.add('status:$charUuid:#$idx');
    if (onReadStatus != null) {
      return onReadStatus!(charUuid, idx);
    }
    return OtaCodec.statusInProgress;
  }

  @override
  Future<void> writeOtaStart(String charUuid) async {
    ops.add('start:$charUuid');
    writes.add(
      _RecordedWrite(
        charUuid,
        Uint8List.fromList(utf8.encode(OtaCodec.startOtaCommand)),
        isProtectedStart: true,
      ),
    );
  }

  @override
  Future<void> writeOtaRawChunk(String charUuid, Uint8List data) async {
    final isEnd = data.length == 7 &&
        utf8.decode(data, allowMalformed: true) == OtaCodec.endOtaCommand;
    ops.add(isEnd ? 'end:$charUuid' : 'chunk:$charUuid:${data.length}');
    writes.add(_RecordedWrite(charUuid, Uint8List.fromList(data)));
  }

  @override
  Future<Map<int, String>> readBoardHashSlots() async {
    _hashPollCount++;
    ops.add('hashPoll:#$_hashPollCount');
    if (onReadHashSlots != null) {
      return onReadHashSlots!(_hashPollCount);
    }
    return const {0: '', 1: '', 2: '', 3: ''};
  }

  @override
  Future<bool> ensureOtaAuthenticated({int maxAttempts = 40}) async {
    ops.add('ensureAuth');
    return ensureAuthResult;
  }
}

void main() {
  group('GATT Fast OTA UUIDs & Legacy Aliases', () {
    test('khớp chính xác 100% UUID firmware 1.14.0 / 1.15.0', () {
      expect(Gatt.otaService, '5b6d1069-a0bc-4875-ba5b-fdc94647d918');
      expect(Gatt.otaStackNimbleChar, 'e0b2b4b4-4b1e-4f3e-8f1e-6b3e4b4b4b4b');
      expect(Gatt.otaMainFirmwareChar, '68311857-4f93-4060-a42d-16da35a5843c');
      expect(Gatt.otaFrontFirmwareChar, '46a7b351-9343-4774-a306-6b533899344a');
      expect(Gatt.otaBmsFirmwareChar, '07765f94-d850-4e87-a2cf-6bae5d9a0b67');
      expect(Gatt.otaControllerFirmwareChar, '4244dedb-7b6b-4774-9525-d37fde1c67da');
      expect(Gatt.logBufferStatsChar, '2c73e84e-0150-4be2-928c-dee3e8e21b52');
      expect(Gatt.memoryInfoChar, Gatt.logBufferStatsChar);
      expect(Gatt.boardManifestChar, '73d50009-ed01-4bb1-bdc2-e89b725a91db');

      // Legacy aliases
      expect(Gatt.otaChar1, Gatt.otaMainFirmwareChar);
      expect(Gatt.otaChar2, Gatt.otaBmsFirmwareChar);
      expect(Gatt.otaChar3, Gatt.otaControllerFirmwareChar);
    });
  });

  group('OtaModels: Model Mapping, Flash Order & Filename Detection', () {
    test('supportedForModel khớp chính xác tất cả 11 biến thể BikeModel', () {
      expect(OtaBoardTarget.supportedForModel(BikeModel.w200), [OtaBoardTarget.mainPcb]);
      expect(
        OtaBoardTarget.supportedForModel(BikeModel.w200b),
        [OtaBoardTarget.mainPcb, OtaBoardTarget.frontPcb],
      );
      expect(
        OtaBoardTarget.supportedForModel(BikeModel.wPlus),
        [OtaBoardTarget.mainPcb, OtaBoardTarget.frontPcb],
      );
      expect(
        OtaBoardTarget.supportedForModel(BikeModel.qt),
        [
          OtaBoardTarget.mainPcb,
          OtaBoardTarget.frontPcb,
          OtaBoardTarget.bms,
          OtaBoardTarget.controller,
        ],
      );
      for (final m in [
        BikeModel.qtS1,
        BikeModel.qtS2,
        BikeModel.qtS2_3kw,
        BikeModel.qtS3,
        BikeModel.qtS3_3kw,
      ]) {
        expect(
          OtaBoardTarget.supportedForModel(m),
          [OtaBoardTarget.vcu, OtaBoardTarget.bms, OtaBoardTarget.controller],
        );
      }
      for (final m in [BikeModel.eraE1, BikeModel.eraE2]) {
        expect(
          OtaBoardTarget.supportedForModel(m),
          [OtaBoardTarget.vcu, OtaBoardTarget.bms, OtaBoardTarget.pcu],
        );
      }
    });

    test('orderedFlashSequence sắp xếp đúng thứ tự chính thức và loại trùng', () {
      final ordered = OtaBoardTarget.orderedFlashSequence([
        OtaBoardTarget.vcu,
        OtaBoardTarget.bms,
        OtaBoardTarget.mainPcb,
        OtaBoardTarget.frontPcb,
        OtaBoardTarget.controller,
        OtaBoardTarget.pcu,
        OtaBoardTarget.bms,
      ]);
      expect(ordered, [
        OtaBoardTarget.pcu,
        OtaBoardTarget.controller,
        OtaBoardTarget.frontPcb,
        OtaBoardTarget.bms,
        OtaBoardTarget.mainPcb,
        OtaBoardTarget.vcu,
      ]);
    });

    test('detectFromFilename nhận diện chính xác theo tiền tố bất kể đường dẫn và chữ hoa', () {
      expect(
        OtaBoardTarget.detectFromFilename('/storage/emulated/0/Download/vcu-1.15.0.bin'),
        OtaBoardTarget.vcu,
      );
      expect(
        OtaBoardTarget.detectFromFilename(r'C:\fw\MAIN_PCB-1.15.0.bin'),
        OtaBoardTarget.mainPcb,
      );
      expect(OtaBoardTarget.detectFromFilename('lcd-1.15.0.bin'), OtaBoardTarget.frontPcb);
      expect(OtaBoardTarget.detectFromFilename('bms-1.15.0.bin'), OtaBoardTarget.bms);
      expect(
        OtaBoardTarget.detectFromFilename('controller-1.15.0.zip'),
        OtaBoardTarget.controller,
      );
      expect(OtaBoardTarget.detectFromFilename('pcu-1.15.0.zip'), OtaBoardTarget.pcu);
      expect(OtaBoardTarget.detectFromFilename('unknown_fw.bin'), isNull);
    });

    test('thuộc tính apiKey, otaCharUuid, manifestSlot, isHeatshrinkZip, rebootsImmediately', () {
      expect(OtaBoardTarget.vcu.apiKey, 'vcu');
      expect(OtaBoardTarget.vcu.otaCharUuid, Gatt.otaMainFirmwareChar);
      expect(OtaBoardTarget.vcu.manifestSlot, 0);
      expect(OtaBoardTarget.vcu.isHeatshrinkZip, isFalse);
      expect(OtaBoardTarget.vcu.rebootsImmediately, isTrue);

      expect(OtaBoardTarget.mainPcb.apiKey, 'mainPcb');
      expect(OtaBoardTarget.mainPcb.otaCharUuid, Gatt.otaMainFirmwareChar);
      expect(OtaBoardTarget.mainPcb.manifestSlot, 0);
      expect(OtaBoardTarget.mainPcb.rebootsImmediately, isTrue);

      expect(OtaBoardTarget.frontPcb.apiKey, 'lcd');
      expect(OtaBoardTarget.frontPcb.otaCharUuid, Gatt.otaFrontFirmwareChar);
      expect(OtaBoardTarget.frontPcb.manifestSlot, 1);
      expect(OtaBoardTarget.frontPcb.rebootsImmediately, isFalse);

      expect(OtaBoardTarget.bms.apiKey, 'bms');
      expect(OtaBoardTarget.bms.otaCharUuid, Gatt.otaBmsFirmwareChar);
      expect(OtaBoardTarget.bms.manifestSlot, 2);
      expect(OtaBoardTarget.bms.rebootsImmediately, isFalse);

      expect(OtaBoardTarget.controller.apiKey, 'controller');
      expect(OtaBoardTarget.controller.otaCharUuid, Gatt.otaControllerFirmwareChar);
      expect(OtaBoardTarget.controller.manifestSlot, 3);
      expect(OtaBoardTarget.controller.isHeatshrinkZip, isTrue);
      expect(OtaBoardTarget.controller.rebootsImmediately, isFalse);

      expect(OtaBoardTarget.pcu.apiKey, 'pcu');
      expect(OtaBoardTarget.pcu.otaCharUuid, Gatt.otaControllerFirmwareChar);
      expect(OtaBoardTarget.pcu.manifestSlot, 3);
      expect(OtaBoardTarget.pcu.isHeatshrinkZip, isTrue);
      expect(OtaBoardTarget.pcu.rebootsImmediately, isFalse);
    });
  });

  group('OtaCodec: CRC-16/XMODEM, Header 6B, Raw DEFLATE w=11, ESP-IDF Hash & Manifest', () {
    test('crc16Xmodem khớp vector chuẩn quốc tế "123456789" == 0x31C3', () {
      expect(OtaCodec.crc16Xmodem(utf8.encode('123456789')), 0x31C3);
      expect(OtaCodec.crc16Xmodem(const []), 0x0000);
    });

    test('buildHeaderPacket tạo chính xác 6 byte [u32be (len|0xCC000000)][u16be crc16]', () {
      final raw = Uint8List.fromList(utf8.encode('123456789'));
      final header = OtaCodec.buildHeaderPacket(raw);
      expect(header.length, 6);
      final bd = ByteData.sublistView(header);
      expect(bd.getUint32(0, Endian.big), 0xCC000009);
      expect(bd.getUint16(4, Endian.big), 0x31C3);
    });

    test('compressFirmware nén Raw DEFLATE windowBits=11 không có zlib header và giải nén 100% chính xác', () {
      // Tạo payload 32KB gồm các khối lặp cách nhau > 4KB và < 1KB để kiểm tra tính hợp lệ với cửa sổ 2KB (windowBits=11)
      final pattern = List.generate(300, (i) => (i * 37 + 11) & 0xFF);
      final raw = Uint8List.fromList([
        ...pattern,
        ...List.filled(4096, 0x5A),
        ...pattern,
        ...List.generate(8192, (i) => (i ^ (i >> 3)) & 0xFF),
        ...pattern,
      ]);

      final compressed = OtaCodec.compressFirmware(raw);
      expect(compressed.length, lessThan(raw.length));

      // Không được có zlib wrapper (thử giải nén với ZLibDecoder(raw: false) PHẢI ném lỗi)
      expect(
        () => ZLibDecoder(raw: false).convert(compressed),
        throwsA(anything),
      );

      // Giải nén bằng Raw DEFLATE windowBits=11 (đúng bộ đệm 2KB của ESP32 ROM tinfl_decompress) phải khớp nguyên bản
      final roundTrip = OtaCodec.decompressFirmware(compressed);
      expect(roundTrip, equals(raw));
    });

    test('verifyEspIdfBinHash xác minh đúng SHA-256(bin[:-32]) == bin[-32:] == expectedHex', () {
      final valid = _makeValidEspIdfBin(4096);
      expect(OtaCodec.verifyEspIdfBinHash(valid.bytes, valid.hashHex), isTrue);
      expect(
        OtaCodec.verifyEspIdfBinHash(valid.bytes, valid.hashHex.toUpperCase()),
        isTrue,
      );

      // SHA-256 trên TOÀN BỘ tệp (bao gồm 32 byte đuôi) KHÔNG khớp expectedHex (đúng lỗi chí mạng của HEAD~1)
      final fullFileHash = sha256.convert(valid.bytes).toString().toLowerCase();
      expect(fullFileHash, isNot(equals(valid.hashHex)));
      expect(OtaCodec.verifyEspIdfBinHash(valid.bytes, fullFileHash), isFalse);

      // Hỏng 1 bit ở phần thân -> fail
      final corruptBody = Uint8List.fromList(valid.bytes);
      corruptBody[100] ^= 0x01;
      expect(OtaCodec.verifyEspIdfBinHash(corruptBody, valid.hashHex), isFalse);

      // Hỏng 1 bit ở 32 byte đuôi -> fail
      final corruptTrailer = Uint8List.fromList(valid.bytes);
      corruptTrailer[corruptTrailer.length - 1] ^= 0x80;
      expect(OtaCodec.verifyEspIdfBinHash(corruptTrailer, valid.hashHex), isFalse);

      // Tệp <= 32 byte -> fail
      expect(OtaCodec.verifyEspIdfBinHash(Uint8List(32), valid.hashHex), isFalse);
    });

    test('parseBoardManifest xử lý chuẩn cả chế độ 4-board và 2-board', () {
      // 4-board mode (Quantum-S / Era / Quantum Gen1)
      expect(
        OtaCodec.parseBoardManifest('1adadba-#-8c02b07-896e9a7'),
        {0: '1adadba', 1: '', 2: '8c02b07', 3: '896e9a7'},
      );
      // 2-board mode (Weaver 200B / Weaver++)
      expect(
        OtaCodec.parseBoardManifest('ABCDEF1234-9876543210\x00\x00'),
        {0: 'abcdef1', 1: '9876543', 2: '', 3: ''},
      );
      // Chuỗi rỗng hoặc toàn '#'
      expect(
        OtaCodec.parseBoardManifest('#-#-#-#'),
        {0: '', 1: '', 2: '', 3: ''},
      );
      expect(
        OtaCodec.parseBoardManifest(null),
        {0: '', 1: '', 2: '', 3: ''},
      );

      expect(
        OtaCodec.matchesInstalledHash(
          installedHash7: '1adadba',
          remoteHash: '1ADADBA0123456789abcdef',
        ),
        isTrue,
      );
      expect(
        OtaCodec.matchesInstalledHash(
          installedHash7: '',
          remoteHash: '1adadba0123',
        ),
        isFalse,
      );
    });

    test('parseMemoryInfo, parseOtaStatusBytes, parseStackIsNimbleBytes giải mã Little Endian chuẩn', () {
      final memBuf = Uint8List(16);
      final bd = ByteData.sublistView(memBuf);
      bd.setUint32(0, 262144, Endian.little);
      bd.setUint32(4, 48128, Endian.little);
      bd.setUint32(8, 22000, Endian.little);
      bd.setUint32(12, 32768, Endian.little);
      final info = OtaCodec.parseMemoryInfo(memBuf)!;
      expect(info.totalBytes, 262144);
      expect(info.freeBytes, 48128);
      expect(info.minFreeBytes, 22000);
      expect(info.largestFreeBlockBytes, 32768);

      expect(OtaCodec.parseOtaStatusBytes(const []), 0);
      expect(OtaCodec.parseOtaStatusBytes([1, 0, 0, 0]), 1);
      expect(OtaCodec.parseOtaStatusBytes([4, 0, 0, 0]), 4);
      expect(OtaCodec.parseStackIsNimbleBytes([1, 0, 0, 0]), isTrue);
      expect(OtaCodec.parseStackIsNimbleBytes([0, 0, 0, 0]), isFalse);
    });

    test('Protected Write frame cho START_OTA đúng 17 byte [u32le cnt][START_OTA][HMAC4]', () {
      final sk = Uint8List.fromList(List.generate(32, (i) => i + 1));
      final frame = BikeSessionCrypto.buildProtectedWrite(
        sessionKey: sk,
        counter: 12,
        characteristicUuid: Gatt.otaMainFirmwareChar,
        data: utf8.encode(OtaCodec.startOtaCommand),
      );
      expect(frame.length, 17);
      expect(ByteData.sublistView(frame).getUint32(0, Endian.little), 12);
      expect(utf8.decode(frame.sublist(4, 13)), 'START_OTA');
      // Kiểm chứng lại 4 byte HMAC độc lập
      final expectedTag = Hmac(sha256, sk).convert([
        0x57, // 'W'
        ...BikeSessionCrypto.u32le(12),
        ...BikeSessionCrypto.uuidToBytes(Gatt.otaMainFirmwareChar),
        ...utf8.encode('START_OTA'),
      ]).bytes.sublist(0, 4);
      expect(frame.sublist(13, 17), equals(expectedTag));
    });
  });

  group('OtaService: Fetch, Download, ESP-IDF SHA-256 & Heatshrink .zip Passthrough', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('ota_service_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('fetchLatest gọi đúng query beta/dev và luôn đóng http.Client', () async {
      final requestedUris = <Uri>[];
      final clients = <_TrackingClient>[];
      final service = OtaService(
        cacheDirProvider: () async => tempDir,
        clientFactory: () {
          final client = _TrackingClient(
            MockClient((req) async {
              requestedUris.add(req.url);
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'version': '1.15.0',
                    'releaseNote': 'Cải thiện hiệu năng OTA',
                    'firmwares': {
                      'vcu': {
                        'location': 'https://cdn.example.com/vcu-1.15.0.bin',
                        'revision': '1.15.0',
                        'hash': 'a' * 64,
                      },
                      'controller': {
                        'location': 'https://cdn.example.com/controller-1.15.0.zip',
                        'revision': '1.15.0',
                        'hash': '896e9a7',
                      },
                    },
                  }),
                ),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }),
          );
          clients.add(client);
          return client;
        },
      );

      final relProd = await service.fetchLatest(beta: false, dev: false);
      expect(requestedUris.last.toString(), 'https://vms.dat.bike/api/v1/firmware?beta=0&dev=false');
      expect(relProd.version, '1.15.0');
      expect(relProd.isBeta, isFalse);
      expect(relProd.firmwareFor(OtaBoardTarget.vcu)?.shortHash7, 'aaaaaaa');
      expect(relProd.firmwareFor(OtaBoardTarget.controller)?.fileExtension, '.zip');
      expect(clients.last.closed, isTrue);

      final relBetaDev = await service.fetchLatest(beta: true, dev: true);
      expect(requestedUris.last.toString(), 'https://vms.dat.bike/api/v1/firmware?beta=1&dev=true');
      expect(relBetaDev.isBeta, isTrue);
      expect(relBetaDev.isDev, isTrue);
      expect(relBetaDev.source, FirmwareCatalogSource.vmsApi);
      expect(clients.last.closed, isTrue);
    });

    test('fetchLatest tự chuyển sang danh mục S3 chính hãng khi vms.dat.bike trả HTTP 401', () async {
      final receivedHeaders = <Map<String, String>>[];
      final clients = <_TrackingClient>[];
      final service = OtaService(
        cacheDirProvider: () async => tempDir,
        clientFactory: () {
          final client = _TrackingClient(
            MockClient((req) async {
              receivedHeaders.add(Map<String, String>.from(req.headers));
              return http.Response('', 401);
            }),
          );
          clients.add(client);
          return client;
        },
      );

      // Prod -> v1.15.0 S3 chính hãng
      final prodRel = await service.fetchLatest(beta: false, dev: false);
      expect(prodRel.source, FirmwareCatalogSource.officialS3Catalog);
      expect(prodRel.version, '1.15.0');
      expect(prodRel.sourceNotice, contains('HTTP 401'));
      expect(
        prodRel.firmwareFor(OtaBoardTarget.vcu)?.location,
        'https://datbike.s3.ap-southeast-1.amazonaws.com/Prod/vcu-1.15.0-0305204.bin',
      );
      expect(prodRel.firmwareFor(OtaBoardTarget.bms)?.shortHash7, 'e701bbe');
      expect(prodRel.firmwareFor(OtaBoardTarget.controller)?.fileExtension, '.zip');

      // Beta -> v1.14.1 S3 chính hãng
      final betaRel = await service.fetchLatest(beta: true, dev: false);
      expect(betaRel.source, FirmwareCatalogSource.officialS3Catalog);
      expect(betaRel.version, '1.14.1');
      expect(betaRel.isBeta, isTrue);

      // Dev -> v1.14.0 S3 chính hãng
      final devRel = await service.fetchLatest(beta: false, dev: true);
      expect(devRel.source, FirmwareCatalogSource.officialS3Catalog);
      expect(devRel.version, '1.14.0');
      expect(devRel.isDev, isTrue);

      // Có truyền sessionToken -> gửi kèm Cookie SESSION_TOKEN
      await service.fetchLatest(sessionToken: 'tok_abc123');
      expect(receivedHeaders.last['Cookie'], 'SESSION_TOKEN=tok_abc123');

      // Tắt fallback -> ném OtaException với statusCode 401
      await expectLater(
        () => service.fetchLatest(allowS3CatalogFallback: false),
        throwsA(
          isA<OtaException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
      expect(clients.every((c) => c.closed), isTrue);
    });

    test('downloadBoard giữ .bin, xác minh ESP-IDF SHA-256, xóa tệp khi hỏng, và giữ nguyên .zip không giải nén', () async {
      final validBin = _makeValidEspIdfBin(1024, seed: 7);
      final corruptBin = Uint8List.fromList(validBin.bytes)..[10] ^= 0xFF;
      // Heatshrink .zip giả lập (KHÔNG phải PKZIP magic 50 4B 03 04 — đúng thực tế Dat Bike!)
      final heatshrinkZipBytes = Uint8List.fromList([0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33, 0x44, 0x55]);

      final clients = <_TrackingClient>[];
      final service = OtaService(
        cacheDirProvider: () async => tempDir,
        clientFactory: () {
          final client = _TrackingClient(
            MockClient((req) async {
              if (req.url.path.endsWith('vcu-ok.bin')) {
                return http.Response.bytes(validBin.bytes, 200);
              }
              if (req.url.path.endsWith('vcu-bad.bin')) {
                return http.Response.bytes(corruptBin, 200);
              }
              if (req.url.path.endsWith('controller-1.15.0.zip')) {
                return http.Response.bytes(heatshrinkZipBytes, 200);
              }
              return http.Response('Not found', 404);
            }),
          );
          clients.add(client);
          return client;
        },
      );

      // 1. .bin hợp lệ -> lưu thành công
      final okFile = await service.downloadBoard(
        BoardFirmware(
          board: 'vcu',
          target: OtaBoardTarget.vcu,
          location: 'https://cdn.example.com/vcu-ok.bin',
          hash: validBin.hashHex,
        ),
      );
      expect(okFile.path.endsWith('.bin'), isTrue);
      expect(await okFile.readAsBytes(), equals(validBin.bytes));

      // 2. .bin hỏng SHA-256 -> ném OtaException và xóa tệp khỏi đĩa
      await expectLater(
        () => service.downloadBoard(
          BoardFirmware(
            board: 'vcu',
            target: OtaBoardTarget.vcu,
            location: 'https://cdn.example.com/vcu-bad.bin',
            hash: validBin.hashHex,
          ),
        ),
        throwsA(isA<OtaException>()),
      );
      final cachedAfterBad = await service.listCachedFiles();
      expect(cachedAfterBad.containsKey('vcu-bad.bin'), isFalse);

      // 3. .zip heatshrink -> KHÔNG giải nén, KHÔNG kiểm tra SHA-256, giữ nguyên từng byte
      final zipFile = await service.downloadBoard(
        const BoardFirmware(
          board: 'controller',
          target: OtaBoardTarget.controller,
          location: 'https://cdn.example.com/controller-1.15.0.zip',
          hash: '896e9a7',
        ),
      );
      expect(zipFile.path.endsWith('.zip'), isTrue);
      expect(await zipFile.readAsBytes(), equals(heatshrinkZipBytes));

      // Kiểm tra mọi http.Client đều đã được đóng
      expect(clients.every((c) => c.closed), isTrue);

      await service.clearCache();
      expect(await service.listCachedFiles(), isEmpty);
    });
  });

  group('OtaUploader: Preflight Safety Checks', () {
    test('chặn khi mất kết nối, chưa xác thực, đang chạy, đang sạc, hoặc RAM < 10000 B; cảnh báo pin < 20%', () async {
      // Mất kết nối
      var uploader = OtaUploader(transport: _MockOtaTransport(isConnected: false));
      var res = await uploader.runPreflightChecks();
      expect(res.ok, isFalse);
      expect(res.blockers.any((b) => b.contains('kết nối')), isTrue);

      // Chưa xác thực
      uploader = OtaUploader(transport: _MockOtaTransport(isAuthenticated: false));
      res = await uploader.runPreflightChecks();
      expect(res.ok, isFalse);
      expect(res.blockers.any((b) => b.contains('xác thực')), isTrue);

      // Đang chạy (>= 0.5 km/h)
      uploader = OtaUploader(transport: _MockOtaTransport(currentSpeedKmh: 2.5));
      res = await uploader.runPreflightChecks();
      expect(res.ok, isFalse);
      expect(res.blockers.any((b) => b.contains('di chuyển')), isTrue);

      // Đang cắm sạc
      uploader = OtaUploader(transport: _MockOtaTransport(isCharging: true));
      res = await uploader.runPreflightChecks();
      expect(res.ok, isFalse);
      expect(res.blockers.any((b) => b.contains('sạc')), isTrue);

      // RAM thấp (< 10000 B)
      uploader = OtaUploader(
        transport: _MockOtaTransport(
          memoryInfo: const BikeMemoryInfo(
            totalBytes: 200000,
            freeBytes: 9999,
            minFreeBytes: 5000,
            largestFreeBlockBytes: 4096,
          ),
        ),
      );
      res = await uploader.runPreflightChecks();
      expect(res.ok, isFalse);
      expect(res.blockers.any((b) => b.contains('RAM')), isTrue);

      // Pin < 20% -> chỉ cảnh báo (warning), vẫn ok == true
      uploader = OtaUploader(transport: _MockOtaTransport(batterySocPct: 15));
      res = await uploader.runPreflightChecks();
      expect(res.ok, isTrue);
      expect(res.blockers, isEmpty);
      expect(res.warnings.any((w) => w.contains('15%')), isTrue);
    });
  });

  group('OtaUploader: Wire Sequence, NimBLE/Bluedroid Pacing, Error Abort & Multi-ECU Ordering', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('ota_uploader_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('NimBLE pacing (50 chunks/check), giải nén đúng payload gốc, và khôi phục BLE trong finally', () async {
      // 14KB dữ liệu entropy cao -> nén ra ~58 chunks * 244B (vượt mốc batch 50!)
      final rawBytes = _makeHighEntropyBytes(14000, seed: 101);
      final file = File('${tempDir.path}${Platform.pathSeparator}bms-test.bin')
        ..writeAsBytesSync(rawBytes);

      final transport = _MockOtaTransport(isNimble: true);
      final uploader = OtaUploader(
        transport: transport,
        postStartDelay: Duration.zero,
        hashPollInterval: Duration.zero,
      );

      final stages = <OtaStage>[];
      await uploader.uploadLocalFile(
        file: file,
        target: OtaBoardTarget.bms,
        onProgress: (p) => stages.add(p.stage),
      );

      final char = Gatt.otaBmsFirmwareChar;
      final compressed = OtaCodec.compressFirmware(rawBytes);
      final expectedChunks = OtaCodec.splitIntoChunks(compressed);
      expect(expectedChunks.length, greaterThan(50));

      // Kiểm tra tuần tự các bước đầu
      expect(transport.ops[0], 'readMemoryInfo');
      expect(transport.ops[1], 'pausePolling');
      expect(transport.ops[2], 'priority:high');
      expect(transport.ops[3], 'readStackNimble');
      expect(transport.ops[4], 'start:$char');
      expect(transport.ops[5], 'status:$char:#1');
      expect(transport.ops[6], 'ensureAuth');
      expect(transport.ops[7], 'status:$char:#2');
      expect(transport.ops[8], 'chunk:$char:6'); // 6-byte header
      expect(transport.ops[9], 'status:$char:#3');

      // Kiểm tra nhịp pacing NimBLE = 50: chunk #50 -> status #4, final chunk -> status #5, sau END_OTA -> status #6
      final startChunkOpIdx = 10;
      expect(transport.ops[startChunkOpIdx + 50], 'status:$char:#4');
      final endOpIdx = transport.ops.indexOf('end:$char');
      expect(transport.ops[endOpIdx - 1], 'status:$char:#5'); // final chunk status check
      expect(transport.ops[endOpIdx + 1], 'status:$char:#6'); // post-END_OTA status check (BMS không reboot main)

      // Kiểm tra khôi phục trong finally
      expect(transport.priorityCalls, [true, false]);
      expect(transport.pauseCount, 1);
      expect(transport.resumeCount, 1);

      // Kiểm chứng dữ liệu wire: START_OTA (protected) + Header 6B + Chunks nén giải nén ra khớp 100% rawBytes + END_OTA
      expect(transport.writes.first.isProtectedStart, isTrue);
      expect(transport.writes[1].data, equals(OtaCodec.buildHeaderPacket(rawBytes)));
      final reassembledCompressed = BytesBuilder();
      for (var i = 2; i < transport.writes.length - 1; i++) {
        expect(transport.writes[i].data.length, lessThanOrEqualTo(OtaCodec.chunkSize));
        reassembledCompressed.add(transport.writes[i].data);
      }
      expect(
        OtaCodec.decompressFirmware(reassembledCompressed.toBytes()),
        equals(rawBytes),
      );
      expect(utf8.decode(transport.writes.last.data), OtaCodec.endOtaCommand);
      expect(stages.last, OtaStage.completed);
    });

    test('Bluedroid pacing (5 chunks/check) gọi readOtaStatus đúng mỗi 5 chunk và chunk cuối', () async {
      // 3000B entropy cao -> ~13 chunks * 244B -> check tại chunk 5, 10, 13 (3 lần trong vòng chunk)
      final rawBytes = _makeHighEntropyBytes(3000, seed: 202);
      final file = File('${tempDir.path}${Platform.pathSeparator}controller-test.zip')
        ..writeAsBytesSync(rawBytes);

      final transport = _MockOtaTransport(isNimble: false);
      final uploader = OtaUploader(
        transport: transport,
        postStartDelay: Duration.zero,
      );

      await uploader.uploadLocalFile(
        file: file,
        target: OtaBoardTarget.controller,
      );

      final char = Gatt.otaControllerFirmwareChar;
      final compressed = OtaCodec.compressFirmware(rawBytes);
      final totalChunks = OtaCodec.splitIntoChunks(compressed).length;
      expect(totalChunks, greaterThan(10));

      // Đếm số status reads giữa header (status #3) và END_OTA
      final headerStatusIdx = transport.ops.indexOf('status:$char:#3');
      final endIdx = transport.ops.indexOf('end:$char');
      final between = transport.ops.sublist(headerStatusIdx + 1, endIdx);

      // Ghi nhận chỉ số chunk (1-based) ngay trước mỗi lần gọi status
      var seenChunks = 0;
      final checkedAtChunks = <int>[];
      for (final op in between) {
        if (op.startsWith('chunk:')) {
          seenChunks++;
        } else if (op.startsWith('status:')) {
          checkedAtChunks.add(seenChunks);
        }
      }
      final expectedChecks = <int>[
        for (var i = 5; i <= totalChunks; i += 5) i,
        if (totalChunks % 5 != 0) totalChunks,
      ];
      expect(checkedAtChunks, equals(expectedChecks));
    });

    test('dừng ngay khi firmware trả status > 1 (2/3/4) và vẫn khôi phục priority + polling trong finally', () async {
      final rawBytes = _makeHighEntropyBytes(3000, seed: 303);
      final file = File('${tempDir.path}${Platform.pathSeparator}lcd-test.bin')
        ..writeAsBytesSync(rawBytes);

      for (final errCode in [2, 3, 4]) {
        final transport = _MockOtaTransport(isNimble: false);
        transport.onReadStatus = (uuid, idx) {
          // Trả mã lỗi ngay ở lần kiểm tra trạng thái thứ 4 (sau batch đầu tiên)
          return idx == 4 ? errCode : OtaCodec.statusInProgress;
        };
        final uploader = OtaUploader(
          transport: transport,
          postStartDelay: Duration.zero,
        );

        await expectLater(
          () => uploader.uploadLocalFile(
            file: file,
            target: OtaBoardTarget.frontPcb,
          ),
          throwsA(
            isA<OtaException>().having((e) => e.statusCode, 'statusCode', errCode),
          ),
        );

        // Không bao giờ gửi END_OTA khi lỗi giữa chừng, và LUÔN khôi phục priority + polling
        expect(transport.ops.any((o) => o.startsWith('end:')), isFalse);
        expect(transport.priorityCalls, [true, false]);
        expect(transport.pauseCount, 1);
        expect(transport.resumeCount, 1);
      }
    });

    test('VCU và MainPCB bỏ qua status check sau END_OTA và không poll manifest 73d50009', () async {
      final rawBytes = _makeHighEntropyBytes(800, seed: 404);
      final file = File('${tempDir.path}${Platform.pathSeparator}vcu-test.bin')
        ..writeAsBytesSync(rawBytes);

      final transport = _MockOtaTransport(isNimble: true);
      final uploader = OtaUploader(
        transport: transport,
        postStartDelay: Duration.zero,
      );

      await uploader.uploadLocalFile(file: file, target: OtaBoardTarget.vcu);

      final char = Gatt.otaMainFirmwareChar;
      final endIdx = transport.ops.indexOf('end:$char');
      final afterEnd = transport.ops.sublist(endIdx + 1);
      expect(afterEnd.any((o) => o.startsWith('status:')), isFalse);
      expect(afterEnd.any((o) => o.startsWith('hashPoll:')), isFalse);
      expect(afterEnd, ['priority:balanced', 'resumePolling']);
    });

    test('uploadRelease 4 bo mạch (Quantum Gen1): nạp đúng thứ tự controller -> frontPcb (+hash) -> verify controller -> bms (+hash) -> mainPcb', () async {
      final mainBin = _makeValidEspIdfBin(512, seed: 1);
      final lcdBin = _makeValidEspIdfBin(512, seed: 2);
      final bmsBin = _makeValidEspIdfBin(512, seed: 3);
      final ctrlZip = Uint8List.fromList([0x10, 0x20, 0x30, 0x40, 0x50, 0x60]);
      const ctrlHash7 = '896e9a7';

      final service = OtaService(
        cacheDirProvider: () async => tempDir,
        clientFactory: () => MockClient((req) async {
          if (req.url.path.endsWith('main.bin')) return http.Response.bytes(mainBin.bytes, 200);
          if (req.url.path.endsWith('lcd.bin')) return http.Response.bytes(lcdBin.bytes, 200);
          if (req.url.path.endsWith('bms.bin')) return http.Response.bytes(bmsBin.bytes, 200);
          if (req.url.path.endsWith('controller.zip')) return http.Response.bytes(ctrlZip, 200);
          return http.Response('404', 404);
        }),
      );

      final release = FirmwareRelease(
        version: '1.15.0',
        releaseNote: 'Multi-ECU test',
        firmwares: {
          'mainPcb': BoardFirmware(
            board: 'mainPcb',
            target: OtaBoardTarget.mainPcb,
            location: 'https://cdn.example.com/main.bin',
            hash: mainBin.hashHex,
          ),
          'lcd': BoardFirmware(
            board: 'lcd',
            target: OtaBoardTarget.frontPcb,
            location: 'https://cdn.example.com/lcd.bin',
            hash: lcdBin.hashHex,
          ),
          'bms': BoardFirmware(
            board: 'bms',
            target: OtaBoardTarget.bms,
            location: 'https://cdn.example.com/bms.bin',
            hash: bmsBin.hashHex,
          ),
          'controller': BoardFirmware(
            board: 'controller',
            target: OtaBoardTarget.controller,
            location: 'https://cdn.example.com/controller.zip',
            hash: ctrlHash7,
          ),
        },
      );

      final transport = _MockOtaTransport(bikeModel: BikeModel.qt, isNimble: true);
      final verifiedSequence = <OtaBoardTarget>[];
      final flashedSequence = <OtaBoardTarget>[];

      // Sau khi frontPcb xong -> trả về cả frontPcb & controller hash khớp;
      // sau khi bms xong -> trả về bms hash khớp.
      transport.onReadHashSlots = (pollIdx) {
        return {
          0: mainBin.hashHex.substring(0, 7),
          1: lcdBin.hashHex.substring(0, 7),
          2: bmsBin.hashHex.substring(0, 7),
          3: ctrlHash7,
        };
      };

      final uploader = OtaUploader(
        transport: transport,
        otaService: service,
        postStartDelay: Duration.zero,
        hashPollInterval: Duration.zero,
      );

      // Truyền danh sách lộn xộn để kiểm chứng sắp xếp tự động
      await uploader.uploadRelease(
        release: release,
        targets: const [
          OtaBoardTarget.mainPcb,
          OtaBoardTarget.bms,
          OtaBoardTarget.frontPcb,
          OtaBoardTarget.controller,
        ],
        onProgress: (p) {
          if (p.stage == OtaStage.startingOta && p.currentBoard != null) {
            flashedSequence.add(p.currentBoard!);
          }
          if (p.stage == OtaStage.verifyingHash && p.currentBoard != null) {
            verifiedSequence.add(p.currentBoard!);
          }
        },
      );

      // Đúng thứ tự nạp: controller -> frontPcb -> bms -> mainPcb
      expect(flashedSequence, [
        OtaBoardTarget.controller,
        OtaBoardTarget.frontPcb,
        OtaBoardTarget.bms,
        OtaBoardTarget.mainPcb,
      ]);

      // Đúng thứ tự verify hash: frontPcb -> controller (hoãn!) -> bms (và KHÔNG verify mainPcb!)
      expect(verifiedSequence, [
        OtaBoardTarget.frontPcb,
        OtaBoardTarget.controller,
        OtaBoardTarget.bms,
      ]);

      // Kiểm tra hashPoll của frontPcb và controller xảy ra TRƯỚC start của BMS,
      // và KHÔNG có hashPoll sau end của mainPcb
      final startBmsIdx = transport.ops.indexOf('start:${Gatt.otaBmsFirmwareChar}');
      final endMainIdx = transport.ops.indexOf('end:${Gatt.otaMainFirmwareChar}');
      final hash1Idx = transport.ops.indexOf('hashPoll:#1');
      final hash2Idx = transport.ops.indexOf('hashPoll:#2');
      expect(hash1Idx, lessThan(startBmsIdx));
      expect(hash2Idx, lessThan(startBmsIdx));
      expect(
        transport.ops.sublist(endMainIdx + 1).any((o) => o.startsWith('hashPoll:')),
        isFalse,
      );
      expect(transport.priorityCalls, [true, false]);
      expect(transport.pauseCount, 1);
      expect(transport.resumeCount, 1);
    });

    test('uploadRelease 3 bo mạch Era (không có FrontPCB): pcu -> verify pcu -> bms -> verify bms -> vcu', () async {
      final vcuBin = _makeValidEspIdfBin(512, seed: 11);
      final bmsBin = _makeValidEspIdfBin(512, seed: 12);
      final pcuZip = Uint8List.fromList([0x01, 0x02, 0x03, 0x04, 0x05]);
      const pcuHash7 = 'f1e2d3c';

      final service = OtaService(
        cacheDirProvider: () async => tempDir,
        clientFactory: () => MockClient((req) async {
          if (req.url.path.endsWith('vcu.bin')) return http.Response.bytes(vcuBin.bytes, 200);
          if (req.url.path.endsWith('bms.bin')) return http.Response.bytes(bmsBin.bytes, 200);
          if (req.url.path.endsWith('pcu.zip')) return http.Response.bytes(pcuZip, 200);
          return http.Response('404', 404);
        }),
      );

      final release = FirmwareRelease(
        version: '1.15.0',
        releaseNote: 'Era test',
        firmwares: {
          'vcu': BoardFirmware(
            board: 'vcu',
            target: OtaBoardTarget.vcu,
            location: 'https://cdn.example.com/vcu.bin',
            hash: vcuBin.hashHex,
          ),
          'bms': BoardFirmware(
            board: 'bms',
            target: OtaBoardTarget.bms,
            location: 'https://cdn.example.com/bms.bin',
            hash: bmsBin.hashHex,
          ),
          'pcu': BoardFirmware(
            board: 'pcu',
            target: OtaBoardTarget.pcu,
            location: 'https://cdn.example.com/pcu.zip',
            hash: pcuHash7,
          ),
        },
      );

      final transport = _MockOtaTransport(bikeModel: BikeModel.eraE1, isNimble: true);
      // Giả lập poll lần 1 trả hash cũ, poll lần 2 mới cập nhật hash mới!
      var pollCounter = 0;
      transport.onReadHashSlots = (_) {
        pollCounter++;
        if (pollCounter == 1) {
          return const {0: '0000000', 1: '', 2: '0000000', 3: '0000000'};
        }
        return {
          0: vcuBin.hashHex.substring(0, 7),
          1: '',
          2: bmsBin.hashHex.substring(0, 7),
          3: pcuHash7,
        };
      };

      final events = <String>[];
      final uploader = OtaUploader(
        transport: transport,
        otaService: service,
        postStartDelay: Duration.zero,
        hashPollInterval: Duration.zero,
      );

      await uploader.uploadRelease(
        release: release,
        targets: const [OtaBoardTarget.vcu, OtaBoardTarget.pcu, OtaBoardTarget.bms],
        onProgress: (p) {
          if (p.stage == OtaStage.startingOta) {
            events.add('flash:${p.currentBoard!.apiKey}');
          } else if (p.stage == OtaStage.verifyingHash) {
            events.add('verify:${p.currentBoard!.apiKey}');
          }
        },
      );

      expect(events, [
        'flash:pcu',
        'verify:pcu',
        'flash:bms',
        'verify:bms',
        'flash:vcu',
      ]);
      expect(pollCounter, greaterThanOrEqualTo(3)); // 2 lần cho pcu (lần 1 cũ, lần 2 mới) + 1 lần cho bms
    });

    test('dừng an toàn và khôi phục BLE nếu ensureOtaAuthenticated thất bại sau START_OTA', () async {
      final rawBytes = _makeHighEntropyBytes(512, seed: 505);
      final file = File('${tempDir.path}${Platform.pathSeparator}bms-reauth-fail.bin')
        ..writeAsBytesSync(rawBytes);

      final transport = _MockOtaTransport(
        firmwareVersion: '1.14.0',
        ensureAuthResult: false,
      );
      final uploader = OtaUploader(
        transport: transport,
        postStartDelay: Duration.zero,
      );

      await expectLater(
        () => uploader.uploadLocalFile(file: file, target: OtaBoardTarget.bms),
        throwsA(isA<OtaException>()),
      );
      expect(transport.firmwareVersion, '1.14.0');
      expect(transport.priorityCalls, [true, false]);
      expect(transport.pauseCount, 1);
      expect(transport.resumeCount, 1);
    });
  });
}
