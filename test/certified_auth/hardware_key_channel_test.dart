import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/certified_auth/hardware_key_channel.dart';

Uint8List _buildDerSignature(Uint8List rRaw, Uint8List sRaw) {
  List<int> encodeInteger(Uint8List bytes) {
    var start = 0;
    while (start < bytes.length - 1 && bytes[start] == 0) {
      start++;
    }
    final trimmed = bytes.sublist(start);
    final needsSignPad = (trimmed[0] & 0x80) != 0;
    final body = <int>[
      if (needsSignPad) 0x00,
      ...trimmed,
    ];
    return <int>[0x02, body.length, ...body];
  }

  final rEnc = encodeInteger(rRaw);
  final sEnc = encodeInteger(sRaw);
  final seqBody = <int>[...rEnc, ...sEnc];
  return Uint8List.fromList(<int>[0x30, seqBody.length, ...seqBody]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(kCertifiedKeyAttestationChannelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  group('derSignatureToRaw64', () {
    test('converts standard 32B r and s with leading 0x00 sign padding', () {
      final r = Uint8List.fromList(List<int>.generate(32, (i) => 0x80 + (i % 64)));
      final s = Uint8List.fromList(List<int>.generate(32, (i) => 0xF0 - (i % 64)));
      final der = _buildDerSignature(r, s);
      // Both r and s have MSB=1 -> each has 0x00 sign byte -> 72 bytes total.
      expect(der.length, 72);

      final raw64 = derSignatureToRaw64(der);
      expect(raw64.length, 64);
      expect(raw64.sublist(0, 32), r);
      expect(raw64.sublist(32, 64), s);
    });

    test('left-pads short r and s (< 32 bytes) to exact 32-byte big-endian', () {
      final r = Uint8List(32);
      r[30] = 0x12;
      r[31] = 0x34;
      final s = Uint8List(32);
      s[31] = 0x7F;

      final der = _buildDerSignature(r, s);
      expect(der.length, lessThan(20));

      final raw64 = derSignatureToRaw64(der);
      expect(raw64.length, 64);
      expect(raw64.sublist(0, 32), r);
      expect(raw64.sublist(32, 64), s);
    });

    test('rejects malformed DER inputs', () {
      // Wrong outer tag
      expect(
        () => derSignatureToRaw64(Uint8List.fromList(<int>[0x31, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01])),
        throwsFormatException,
      );
      // Truncated sequence
      expect(
        () => derSignatureToRaw64(Uint8List.fromList(<int>[0x30, 0x20, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01])),
        throwsFormatException,
      );
      // Trailing bytes inside SEQUENCE
      expect(
        () => derSignatureToRaw64(Uint8List.fromList(<int>[0x30, 0x07, 0x02, 0x01, 0x01, 0x02, 0x01, 0x02, 0x99])),
        throwsFormatException,
      );
      // Integer > 32 significant bytes
      final tooLarge = Uint8List.fromList(<int>[
        0x30,
        38,
        0x02,
        33,
        ...List<int>.filled(33, 0x11),
        0x02,
        1,
        0x01,
      ]);
      expect(() => derSignatureToRaw64(tooLarge), throwsFormatException);
    });
  });

  group('spkiToP256UncompressedPoint & generateDatBikeKeyAlias', () {
    test('extracts 65-byte uncompressed point from valid 91-byte P-256 SPKI DER', () {
      final point = Uint8List.fromList(<int>[
        0x04,
        ...List<int>.generate(32, (i) => i + 1),
        ...List<int>.generate(32, (i) => 0x80 + i),
      ]);
      final spki = Uint8List.fromList(<int>[...kP256SpkiPrefix, ...point]);
      expect(spki.length, 91);

      expect(spkiToP256UncompressedPoint(spki), point);
    });

    test('rejects invalid SPKI length or header', () {
      expect(
        () => spkiToP256UncompressedPoint(Uint8List(90)),
        throwsFormatException,
      );
      final badHeader = Uint8List(91);
      badHeader[26] = 0x04;
      expect(
        () => spkiToP256UncompressedPoint(badHeader),
        throwsFormatException,
      );
    });

    test('generateDatBikeKeyAlias matches db_<uuidv4> format', () {
      final alias = generateDatBikeKeyAlias(Random(42));
      expect(
        RegExp(
          r'^db_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(alias),
        isTrue,
      );
    });
  });

  group('MethodChannelHardwareKeyService', () {
    test('generateKey passes alias and challengeBase64 and parses HardwareKeyInfo', () async {
      final capturedCalls = <MethodCall>[];
      final fakeSpki = Uint8List.fromList(List<int>.filled(91, 0x30));
      final fakeUncompressedHex = '04${'aa' * 32}${'bb' * 32}';

      messenger.setMockMethodCallHandler(channel, (call) async {
        capturedCalls.add(call);
        expect(call.method, 'generateKey');
        return <String, dynamic>{
          'alias': call.arguments['alias'],
          'publicKeySpkiBase64': base64Encode(fakeSpki),
          'publicKeyUncompressedHex': fakeUncompressedHex,
          'certChainBase64': <String>['Y2VydDE=', 'Y2VydDI='],
          'securityLevel': 'STRONGBOX',
          'created': true,
        };
      });

      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => true,
      );

      final challenge = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
      final info = await service.generateKey(
        alias: 'lab_key_1',
        challenge: challenge,
      );

      expect(capturedCalls, hasLength(1));
      expect(capturedCalls.single.arguments, <String, dynamic>{
        'alias': 'lab_key_1',
        'challengeBase64': base64Encode(challenge),
      });
      expect(info.exists, isTrue);
      expect(info.created, isTrue);
      expect(info.alias, 'lab_key_1');
      expect(info.securityLevel, 'STRONGBOX');
      expect(info.isHardwareBacked, isTrue);
      expect(info.certChainBase64, <String>['Y2VydDE=', 'Y2VydDI=']);
      expect(info.publicKeySpkiBytes, fakeSpki);
      expect(info.publicKeyUncompressedBytes?.length, 65);
      expect(info.toJson()['certChainLength'], 2);
    });

    test('getKeyInfo handles non-existent key cleanly without creating one', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getKeyInfo');
        return <String, dynamic>{
          'exists': false,
          'alias': call.arguments['alias'],
          'publicKeySpkiBase64': null,
          'publicKeyUncompressedHex': null,
          'certChainBase64': <String>[],
          'securityLevel': 'NONE',
        };
      });

      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => true,
      );

      final info = await service.getKeyInfo(alias: 'missing_key');
      expect(info.exists, isFalse);
      expect(info.created, isFalse);
      expect(info.publicKeySpkiBase64, isNull);
      expect(info.publicKeyUncompressedBytes, isNull);
      expect(info.certChainBase64, isEmpty);
      expect(info.securityLevel, 'NONE');
      expect(info.isHardwareBacked, isFalse);
    });

    test('signPayload returns DER and raw 64-byte signature', () async {
      final r = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      final s = Uint8List.fromList(List<int>.generate(32, (i) => 0xA0 + i));
      final der = _buildDerSignature(r, s);
      final expectedRaw = Uint8List.fromList(<int>[...r, ...s]);

      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'signPayload');
        expect(call.arguments['alias'], kDefaultCertifiedKeyAlias);
        expect(
          call.arguments['payloadBase64'],
          base64Encode(utf8.encode('challenge-payload')),
        );
        return <String, dynamic>{
          'derSignatureBase64': base64Encode(der),
          'rawSignature64Base64': base64Encode(expectedRaw),
          'rawSignature64Hex': bytesToHex(expectedRaw),
        };
      });

      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => true,
      );

      final sig = await service.signPayload(
        payload: Uint8List.fromList(utf8.encode('challenge-payload')),
      );

      expect(sig.derBytes, der);
      expect(sig.raw64Bytes, expectedRaw);
      expect(sig.rawSignature64Hex, bytesToHex(expectedRaw));
      expect(sig.rawSignature64Hex.length, 128);
    });

    test('HardwareSignature.fromMap derives raw64 in Dart when only DER is provided', () {
      final r = Uint8List.fromList(List<int>.filled(32, 0x22));
      final s = Uint8List.fromList(List<int>.filled(32, 0x99));
      final der = _buildDerSignature(r, s);

      final sig = HardwareSignature.fromMap(<Object?, Object?>{
        'derSignatureBase64': base64Encode(der),
      });

      expect(sig.raw64Bytes.sublist(0, 32), r);
      expect(sig.raw64Bytes.sublist(32, 64), s);
      expect(sig.rawSignature64Hex, '${'22' * 32}${'99' * 32}');
    });

    test('deleteKey returns boolean deleted flag', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'deleteKey');
        return <String, dynamic>{'deleted': true};
      });

      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => true,
      );

      expect(await service.deleteKey(alias: 'old_key'), isTrue);
    });

    test('throws graceful UNSUPPORTED_PLATFORM error on non-Android', () async {
      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => false,
      );

      await expectLater(
        service.getKeyInfo(),
        throwsA(
          isA<HardwareKeyException>()
              .having((e) => e.code, 'code', 'UNSUPPORTED_PLATFORM')
              .having((e) => e.isUnsupportedPlatform, 'isUnsupportedPlatform', isTrue),
        ),
      );
    });

    test('wraps PlatformException and MissingPluginException into HardwareKeyException', () async {
      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => true,
      );

      // MissingPluginException when no handler is registered
      await expectLater(
        service.getKeyInfo(),
        throwsA(
          isA<HardwareKeyException>()
              .having((e) => e.isUnsupportedPlatform, 'isUnsupportedPlatform', isTrue),
        ),
      );

      // PlatformException KEY_NOT_FOUND
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(
          code: 'KEY_NOT_FOUND',
          message: 'Alias missing',
        );
      });

      await expectLater(
        service.signPayload(payload: Uint8List.fromList(<int>[1, 2, 3])),
        throwsA(
          isA<HardwareKeyException>()
              .having((e) => e.isKeyNotFound, 'isKeyNotFound', isTrue)
              .having((e) => e.message, 'message', 'Alias missing'),
        ),
      );
    });

    test('validates arguments before invoking native channel', () async {
      final service = MethodChannelHardwareKeyService(
        isSupportedPlatform: () => true,
      );

      await expectLater(
        service.generateKey(alias: '   '),
        throwsA(
          isA<HardwareKeyException>()
              .having((e) => e.code, 'code', 'INVALID_ARGUMENT'),
        ),
      );

      await expectLater(
        service.generateKey(
          alias: 'valid',
          challenge: Uint8List.fromList(<int>[1]),
          challengeBase64: 'AQ==',
        ),
        throwsA(
          isA<HardwareKeyException>()
              .having((e) => e.code, 'code', 'INVALID_ARGUMENT'),
        ),
      );
    });
  });
}
