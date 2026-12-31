import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_logger.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_models.dart';
import 'package:mybike_app/core/certified_auth/hardware_key_channel.dart';
import 'package:mybike_app/core/certified_auth/vms_attest_client.dart';

class _FakeHardwareKeyService implements HardwareKeyService {
  _FakeHardwareKeyService({this.keyInitiallyExists = false});

  bool keyInitiallyExists;
  bool keyExists = false;
  Uint8List? lastChallenge;
  Uint8List? lastSignedPayload;
  int generateCount = 0;

  static final Uint8List _fakeSpki = Uint8List(91)
    ..setRange(0, 26, kP256SpkiPrefix)
    ..[26] = 0x04
    ..fillRange(27, 91, 0x33);

  static final Uint8List _fakeRawSig64 = Uint8List(64)..fillRange(0, 64, 0x44);
  static final Uint8List _fakeDerSig = Uint8List.fromList([
    0x30, 0x44,
    0x02, 0x20, ...List<int>.filled(32, 0x44),
    0x02, 0x20, ...List<int>.filled(32, 0x44),
  ]);

  @override
  Future<HardwareKeyInfo> generateKey({
    String alias = kDefaultCertifiedKeyAlias,
    Uint8List? challenge,
    String? challengeBase64,
  }) async {
    generateCount++;
    keyExists = true;
    lastChallenge = challenge ??
        (challengeBase64 == null ? null : Uint8List.fromList(base64Decode(challengeBase64)));
    return _info(alias, exists: true, created: true);
  }

  @override
  Future<HardwareKeyInfo> getKeyInfo({
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    final exists = keyExists || keyInitiallyExists;
    if (!exists) {
      return HardwareKeyInfo(exists: false, alias: alias);
    }
    return _info(alias, exists: true, created: false);
  }

  @override
  Future<HardwareSignature> signPayload({
    required Uint8List payload,
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    lastSignedPayload = Uint8List.fromList(payload);
    return HardwareSignature(
      derSignatureBase64: base64Encode(_fakeDerSig),
      rawSignature64Base64: base64Encode(_fakeRawSig64),
      rawSignature64Hex: bytesToHex(_fakeRawSig64),
    );
  }

  @override
  Future<bool> deleteKey({String alias = kDefaultCertifiedKeyAlias}) async {
    final existed = keyExists || keyInitiallyExists;
    keyExists = false;
    keyInitiallyExists = false;
    return existed;
  }

  HardwareKeyInfo _info(String alias, {required bool exists, required bool created}) {
    return HardwareKeyInfo(
      exists: exists,
      alias: alias,
      publicKeySpkiBase64: base64Encode(_fakeSpki),
      publicKeyUncompressedHex: bytesToHex(_fakeSpki.sublist(26)),
      certChainBase64: const ['ZmFrZUNlcnQx', 'ZmFrZUNlcnQy'],
      securityLevel: 'TEE',
      created: created,
    );
  }
}

Uint8List _sampleUntilResetCert({String mac = 'aabbccddeeff'}) {
  final out = Uint8List(kPhoneCertificateUntilResetBytes);
  out[0] = kSignedPhoneCertificateTag;
  out[1] = 0x02;
  out[2] = 0x00;
  out[3] = 0x01;
  out.setRange(4, 10, hexToBytes(mac));
  out[10] = 0x04;
  out.fillRange(11, 75, 0x33);
  out.setRange(75, 91, hexToBytes('00112233445566778899aabbccddeeff'));
  out.fillRange(91, 155, 0x66);
  return out;
}

Uint8List _sampleApproval() {
  final out = Uint8List(kFirmwareApprovalBytes);
  out[0] = kSignedFirmwareApprovalTag;
  out[1] = 0x01;
  out[2] = 0x00;
  out[3] = 0x05;
  out[4] = FirmwareTarget.mainPcb.code;
  out[5] = FirmwareApprovalScope.boardSpecific.code;
  out.setRange(6, 12, hexToBytes('aabbccddeeff'));
  out[12] = 0x00;
  out[13] = 0x08;
  out[14] = 0x00;
  out[15] = 0x00; // 524288B
  out.fillRange(16, 48, 0xaa);
  out.fillRange(48, 112, 0xbb);
  return out;
}

void main() {
  final validNonceB64Url =
      base64UrlEncodeNoPad(List<int>.generate(32, (i) => i + 1));

  group('VmsAttestClient', () {
    test('registerDevice HTTP 200 generates key with nonce challenge and stores sessionToken', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final fakeKey = _FakeHardwareKeyService();

      Map<String, dynamic>? capturedRegisterBody;
      final mockHttp = MockClient((request) async {
        if (request.url.path == '/api/v1/attest/nonce' && request.method == 'GET') {
          return http.Response(jsonEncode({'nonce': validNonceB64Url}), 200);
        }
        if (request.url.path == '/api/v1/attest/register' && request.method == 'POST') {
          capturedRegisterBody =
              jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({'sessionToken': 'eyJhbGciOiJFUzI1NiJ9.session.token'}),
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      final client = VmsAttestClient(
        httpClient: mockHttp,
        hardwareKeyService: fakeKey,
        logger: logger,
      );

      final result = await client.registerDevice(
        integrityToken: 'sample_integrity_token_xyz',
        googleIdToken: 'sample_google_id_token',
        keyAlias: 'db_test-alias',
      );

      expect(result.ok, isTrue);
      expect(result.httpStatus, 200);
      expect(result.sessionToken, 'eyJhbGciOiJFUzI1NiJ9.session.token');
      expect(client.currentSessionToken, result.sessionToken);
      expect(fakeKey.generateCount, 1);
      expect(fakeKey.lastChallenge?.length, 32);

      expect(capturedRegisterBody, isNotNull);
      expect(capturedRegisterBody!['platform'], 'android');
      expect(capturedRegisterBody!['keyId'], 'db_test-alias');
      expect(capturedRegisterBody!['nonce'], validNonceB64Url);
      expect(capturedRegisterBody!['integrityToken'], 'sample_integrity_token_xyz');
      expect(capturedRegisterBody!['idToken'], 'sample_google_id_token');
    });

    test('registerDevice HTTP 403 device_integrity_failed logs transparent explanation', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final fakeKey = _FakeHardwareKeyService();

      final mockHttp = MockClient((request) async {
        if (request.url.path == '/api/v1/attest/nonce') {
          return http.Response(jsonEncode({'nonce': validNonceB64Url}), 200);
        }
        if (request.url.path == '/api/v1/attest/register') {
          return http.Response(
            jsonEncode({'error': 'device_integrity_failed'}),
            403,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('Not found', 404);
      });

      final client = VmsAttestClient(
        httpClient: mockHttp,
        hardwareKeyService: fakeKey,
        logger: logger,
      );

      final result = await client.registerDevice();
      expect(result.ok, isFalse);
      expect(result.httpStatus, 403);
      expect(result.isDeviceIntegrityFailed, isTrue);
      expect(result.errorCode, 'DEVICE_INTEGRITY_FAILED');
      expect(result.explanation, contains('vn.mybike.mybike_app'));
      expect(result.explanation, contains('Play Integrity'));
      expect(logger.entries.any((e) => e.step == 'vms_attest_register'), isTrue);
    });

    test('refreshAssertion signs base64 clientData JSON and handles 200 & 401', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final fakeKey = _FakeHardwareKeyService(keyInitiallyExists: true);

      var failAssertion = false;
      Map<String, dynamic>? sentBody;
      final mockHttp = MockClient((request) async {
        if (request.url.path == '/api/v1/attest/nonce') {
          return http.Response(jsonEncode({'nonce': validNonceB64Url}), 200);
        }
        if (request.url.path == '/api/v1/attest/assertion') {
          sentBody = jsonDecode(request.body) as Map<String, dynamic>;
          if (failAssertion) {
            return http.Response(jsonEncode({'error': 'invalid_signature'}), 401);
          }
          return http.Response(jsonEncode({'sessionToken': 'fresh_token_123456'}), 200);
        }
        return http.Response('Not found', 404);
      });

      final client = VmsAttestClient(
        httpClient: mockHttp,
        hardwareKeyService: fakeKey,
        logger: logger,
        clock: () => DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );

      final okRes = await client.refreshAssertion(keyAlias: 'db_assert');
      expect(okRes.ok, isTrue);
      expect(okRes.sessionToken, 'fresh_token_123456');
      expect(sentBody!['platform'], 'android');
      expect(sentBody!['keyId'], 'db_assert');
      final decodedClientData =
          jsonDecode(utf8.decode(base64Decode(sentBody!['clientData'] as String)))
              as Map<String, dynamic>;
      expect(decodedClientData['nonce'], validNonceB64Url);
      expect(decodedClientData['ts'], 1700000000000);

      failAssertion = true;
      final errRes = await client.refreshAssertion(keyAlias: 'db_assert');
      expect(errRes.ok, isFalse);
      expect(errRes.httpStatus, 401);
      expect(errRes.errorCode, 'invalid_signature');
    });

    test('fetchFirmwareList sends Cache-Control, Bearer, and X-Google-ID-Token only when dev=true', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final fakeKey = _FakeHardwareKeyService();

      final recordedHeaders = <Map<String, String>>[];
      final recordedQueries = <Map<String, String>>[];
      final mockHttp = MockClient((request) async {
        recordedHeaders.add(Map<String, String>.from(request.headers));
        recordedQueries.add(Map<String, String>.from(request.url.queryParameters));

        if (request.url.queryParameters['beta'] == 'true' &&
            request.url.queryParameters['dev'] == 'false') {
          return http.Response(jsonEncode({'error': 'unauthorized'}), 401);
        }

        return http.Response(
          jsonEncode({
            'version': '1.15.1',
            'releaseNote': 'Certified access',
            'firmwares': {
              'mainPcb': {
                'hash': 'abc',
                'url': 'https://example.com/main.bin',
                'size': 524288,
                'sha256': 'a' * 64,
                'approval': base64Encode(_sampleApproval()),
              },
            },
          }),
          200,
        );
      });

      final client = VmsAttestClient(
        httpClient: mockHttp,
        hardwareKeyService: fakeKey,
        logger: logger,
      );

      // Prod/beta (dev=false) must NOT include X-Google-ID-Token even if supplied.
      final betaRes = await client.fetchFirmwareList(
        beta: true,
        dev: false,
        bearerTokenOverride: 'my_bearer_token_12345',
        googleIdTokenOverride: 'google_id_should_not_be_sent',
      );
      expect(betaRes.kind, FirmwareListAnswerKind.failed);
      expect(betaRes.httpStatus, 401);
      expect(recordedHeaders[0]['Cache-Control'], 'no-cache');
      expect(recordedHeaders[0]['Authorization'], 'Bearer my_bearer_token_12345');
      expect(recordedHeaders[0].containsKey('X-Google-ID-Token'), isFalse);

      // Dev channel (dev=true) MUST include X-Google-ID-Token.
      final devRes = await client.fetchFirmwareList(
        beta: false,
        dev: true,
        bearerTokenOverride: 'my_bearer_token_12345',
        googleIdTokenOverride: 'google_dev_token_99999',
      );
      expect(devRes.kind, FirmwareListAnswerKind.release);
      expect(devRes.version, '1.15.1');
      expect(devRes.firmwares['mainPcb']?.parsedApproval, isNotNull);
      expect(recordedHeaders[1]['X-Google-ID-Token'], 'google_dev_token_99999');
      expect(recordedQueries[1], {'beta': 'false', 'dev': 'true'});
    });

    test('requestPhoneCertificate signs 59B message and validates certificate kind', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final fakeKey = _FakeHardwareKeyService(keyInitiallyExists: true);

      Map<String, dynamic>? sentBody;
      var mismatchKind = false;
      final mockHttp = MockClient((request) async {
        if (request.url.path == '/api/v1/attest/nonce') {
          return http.Response(jsonEncode({'nonce': validNonceB64Url}), 200);
        }
        if (request.url.path == '/api/v1/attest/authorization-certificate') {
          sentBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'certificate': base64Encode(_sampleUntilResetCert()),
              'kind': mismatchKind ? 'permanent' : 'until_reset',
            }),
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      final client = VmsAttestClient(
        httpClient: mockHttp,
        hardwareKeyService: fakeKey,
        logger: logger,
      );

      final res = await client.requestPhoneCertificate(
        boardMac: 'AA:BB:CC:DD:EE:FF',
        signerKeyId: 1,
        bootNumberHex: '00112233445566778899aabbccddeeff',
        bearerTokenOverride: 'bearer_abc123456789',
      );
      expect(res.ok, isTrue);
      expect(res.certificate, isNotNull);
      expect(res.certificate!.kind, PhoneCertificateKind.untilReset);
      expect(fakeKey.lastSignedPayload?.length, 59);
      expect(sentBody!['mac'], 'aabbccddeeff');
      expect(sentBody!['protocol'], 1);

      mismatchKind = true;
      final badKind = await client.requestPhoneCertificate(
        boardMac: 'aabbccddeeff',
        bearerTokenOverride: 'bearer_abc123456789',
      );
      expect(badKind.ok, isFalse);
      expect(badKind.errorCode, 'certificate_kind_mismatch');
    });

    test('requestFirmwareApproval parses 112B response & runFullRegistrationDiagnostic aggregates steps', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final fakeKey = _FakeHardwareKeyService();

      final mockHttp = MockClient((request) async {
        switch (request.url.path) {
          case '/api/v1/attest/nonce':
            return http.Response(jsonEncode({'nonce': validNonceB64Url}), 200);
          case '/api/v1/attest/register':
            return http.Response(jsonEncode({'error': 'device_integrity_failed'}), 403);
          case '/api/v1/attest/assertion':
            return http.Response(jsonEncode({'error': 'key_not_found'}), 404);
          case '/api/v1/firmware':
            return http.Response(jsonEncode({'error': 'unauthorized'}), 401);
          case '/api/v1/firmware/approval':
            return http.Response(
              jsonEncode({'approval': base64Encode(_sampleApproval())}),
              200,
            );
          default:
            return http.Response('Not found', 404);
        }
      });

      final client = VmsAttestClient(
        httpClient: mockHttp,
        hardwareKeyService: fakeKey,
        logger: logger,
      );

      final approvalRes = await client.requestFirmwareApproval(
        boardMac: 'aabbccddeeff',
        target: FirmwareTarget.mainPcb,
        fileSize: 524288,
        sha256Hex: 'a' * 64,
        bearerTokenOverride: 'bearer_token_test',
      );
      expect(approvalRes.ok, isTrue);
      expect(approvalRes.approval?.fileSize, 524288);

      final full = await client.runFullRegistrationDiagnostic();
      expect(full.overallSuccess, isFalse);
      expect(full.steps.length, 4);
      expect(full.steps[0].ok, isTrue); // nonce succeeded
      expect(full.steps[1].httpStatus, 403); // register rejected
      expect(full.steps[2].httpStatus, 404); // assertion rejected
      expect(full.steps[3].httpStatus, 401); // firmware list rejected
    });
  });
}
