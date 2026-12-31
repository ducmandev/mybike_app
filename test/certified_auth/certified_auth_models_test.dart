import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_models.dart';
import 'package:mybike_app/core/certified_auth/hardware_key_channel.dart';

Uint8List _makeFakePhoneCert({
  required bool untilReset,
  int signerKeyId = 7,
  String boardMacHex = 'aabbccddeeff',
  String bootNumberHex = '00112233445566778899aabbccddeeff',
  int phoneKeyFill = 0x22,
  int sigFill = 0x55,
}) {
  final len = untilReset
      ? kPhoneCertificateUntilResetBytes
      : kPhoneCertificatePermanentBytes;
  final out = Uint8List(len);
  out[0] = kSignedPhoneCertificateTag;
  out[1] = untilReset ? 0x02 : 0x01;
  out[2] = (signerKeyId >> 8) & 0xFF;
  out[3] = signerKeyId & 0xFF;
  out.setRange(4, 10, hexToBytes(boardMacHex));
  out[10] = 0x04; // uncompressed P-256 point prefix
  for (var i = 11; i < 75; i++) {
    out[i] = phoneKeyFill;
  }
  if (untilReset) {
    out.setRange(75, 91, hexToBytes(bootNumberHex));
    for (var i = 91; i < 155; i++) {
      out[i] = sigFill;
    }
  } else {
    for (var i = 75; i < 139; i++) {
      out[i] = sigFill;
    }
  }
  return out;
}

Uint8List _makeFakeFirmwareApproval({
  int signerKeyId = 3,
  int targetCode = 1, // mainPcb
  int scopeCode = 1, // fleet
  String boardMacHex = '000000000000',
  int fileSize = 512000,
  int shaFill = 0xab,
  int sigFill = 0xcd,
}) {
  final out = Uint8List(kFirmwareApprovalBytes);
  out[0] = kSignedFirmwareApprovalTag;
  out[1] = 0x01;
  out[2] = (signerKeyId >> 8) & 0xFF;
  out[3] = signerKeyId & 0xFF;
  out[4] = targetCode;
  out[5] = scopeCode;
  out.setRange(6, 12, hexToBytes(boardMacHex));
  out[12] = (fileSize >> 24) & 0xFF;
  out[13] = (fileSize >> 16) & 0xFF;
  out[14] = (fileSize >> 8) & 0xFF;
  out[15] = fileSize & 0xFF;
  for (var i = 16; i < 48; i++) {
    out[i] = shaFill;
  }
  for (var i = 48; i < 112; i++) {
    out[i] = sigFill;
  }
  return out;
}

void main() {
  group('selectAccessProtocol', () {
    test('returns certified for >= 1.15.1 and 0.0.0 dev build', () {
      expect(selectAccessProtocol('1.15.1'), AccessProtocol.certified);
      expect(selectAccessProtocol('1.15.2'), AccessProtocol.certified);
      expect(selectAccessProtocol('1.16.0'), AccessProtocol.certified);
      expect(selectAccessProtocol('2.0.0'), AccessProtocol.certified);
      expect(selectAccessProtocol('1.15.1-rc1'), AccessProtocol.certified);
      expect(selectAccessProtocol('0.0.0'), AccessProtocol.certified);
      expect(selectAccessProtocol(' 0.0.0-dev '), AccessProtocol.certified);
    });

    test('returns legacy for versions < 1.15.1', () {
      expect(selectAccessProtocol('1.15.0'), AccessProtocol.legacy);
      expect(selectAccessProtocol('1.14.1'), AccessProtocol.legacy);
      expect(selectAccessProtocol('1.14.0'), AccessProtocol.legacy);
      expect(selectAccessProtocol('0.9.9'), AccessProtocol.legacy);
      expect(selectAccessProtocol('1.15.0-beta.2'), AccessProtocol.legacy);
    });

    test('returns unknown for null, empty, or malformed version strings', () {
      expect(selectAccessProtocol(null), AccessProtocol.unknown);
      expect(selectAccessProtocol(''), AccessProtocol.unknown);
      expect(selectAccessProtocol('   '), AccessProtocol.unknown);
      expect(selectAccessProtocol('v1.15.1'), AccessProtocol.unknown);
      expect(selectAccessProtocol('1.15'), AccessProtocol.unknown);
      expect(selectAccessProtocol('invalid'), AccessProtocol.unknown);
    });
  });

  group('parsePhoneCertificate', () {
    test('parses valid 139B permanent certificate and checks fits()', () {
      final raw = _makeFakePhoneCert(untilReset: false, signerKeyId: 12);
      final parsed = parsePhoneCertificate(raw);

      expect(parsed, isNotNull);
      expect(parsed!.kind, PhoneCertificateKind.permanent);
      expect(parsed.signerKeyId, 12);
      expect(parsed.boardMacHex, 'aabbccddeeff');
      expect(parsed.bootNumberBytes, isNull);
      expect(parsed.phoneKeyBytes.length, 65);
      expect(parsed.signatureBytes.length, 64);
      expect(
        parsed.fits(boardMacHex: 'AAbbCCddEEff', signerKeyId: 12),
        isTrue,
      );
      expect(
        parsed.fits(boardMacHex: '112233445566', signerKeyId: 12),
        isFalse,
      );
      expect(
        parsed.fits(boardMacHex: 'aabbccddeeff', signerKeyId: 99),
        isFalse,
      );
    });

    test('parses valid 155B until_reset certificate and requires bootNumber fit', () {
      final raw = _makeFakePhoneCert(untilReset: true, signerKeyId: 5);
      final parsed = parsePhoneCertificateBase64(base64Encode(raw));

      expect(parsed, isNotNull);
      expect(parsed!.kind, PhoneCertificateKind.untilReset);
      expect(parsed.bootNumberHex, '00112233445566778899aabbccddeeff');
      expect(
        parsed.fits(
          boardMacHex: 'aabbccddeeff',
          signerKeyId: 5,
          bootNumberHex: '00112233445566778899aabbccddeeff',
        ),
        isTrue,
      );
      expect(
        parsed.fits(
          boardMacHex: 'aabbccddeeff',
          signerKeyId: 5,
          bootNumberHex: 'ffffffffffffffffffffffffffffffff',
        ),
        isFalse,
      );
      expect(
        parsed.fits(boardMacHex: 'aabbccddeeff', signerKeyId: 5),
        isFalse,
      );
    });

    test('rejects malformed certificates', () {
      expect(parsePhoneCertificate(Uint8List(100)), isNull);

      final zeroSigner = _makeFakePhoneCert(untilReset: false, signerKeyId: 0);
      expect(parsePhoneCertificate(zeroSigner), isNull);

      final badPrefix = _makeFakePhoneCert(untilReset: false);
      badPrefix[10] = 0x02; // compressed instead of 0x04
      expect(parsePhoneCertificate(badPrefix), isNull);

      final badTag = _makeFakePhoneCert(untilReset: true);
      badTag[0] = 0x99;
      expect(parsePhoneCertificate(badTag), isNull);
    });
  });

  group('parseFirmwareApproval', () {
    test('parses valid 112B fleet and board-specific approvals', () {
      final fleetRaw = _makeFakeFirmwareApproval(
        signerKeyId: 2,
        targetCode: 2, // vcu
        scopeCode: 1, // fleet
        boardMacHex: '000000000000',
        fileSize: 1200000,
      );
      final fleet = parseFirmwareApproval(fleetRaw);
      expect(fleet, isNotNull);
      expect(fleet!.target, FirmwareTarget.vcu);
      expect(fleet.scope, FirmwareApprovalScope.fleet);
      expect(fleet.fileSize, 1200000);
      expect(fleet.signerKeyId, 2);

      final boardRaw = _makeFakeFirmwareApproval(
        signerKeyId: 4,
        targetCode: 5, // controller
        scopeCode: 2, // board_specific
        boardMacHex: '112233445566',
        fileSize: 300000,
      );
      final board = parseFirmwareApprovalBase64(base64Encode(boardRaw));
      expect(board, isNotNull);
      expect(board!.target, FirmwareTarget.controller);
      expect(board.scope, FirmwareApprovalScope.boardSpecific);
      expect(board.boardMacHex, '112233445566');
    });

    test('rejects invalid fleet MAC, oversized file, or bad length', () {
      final badFleetMac = _makeFakeFirmwareApproval(
        scopeCode: 1,
        boardMacHex: '112233445566',
      );
      expect(parseFirmwareApproval(badFleetMac), isNull);

      final tooBigController = _makeFakeFirmwareApproval(
        targetCode: 5, // controller max = 393202
        fileSize: 393203,
      );
      expect(parseFirmwareApproval(tooBigController), isNull);

      expect(parseFirmwareApproval(Uint8List(111)), isNull);
    });
  });

  group('BLE frame parsers & builders', () {
    test('parseOwnerRead decodes challenge, authenticated, and locked frames', () {
      final challengeRaw = Uint8List(19)
        ..[0] = 0x01
        ..[1] = 0x00
        ..[2] = 0x00;
      challengeRaw.fillRange(3, 19, 0xaa);
      final challenge = parseOwnerRead(challengeRaw);
      expect(challenge, isNotNull);
      expect(challenge!.state, OwnerReadState.challenge);
      expect(challenge.bikeNonce!.length, 16);

      final authRaw = Uint8List(19)
        ..[0] = 0x01
        ..[1] = 0x01
        ..[2] = 0x01;
      authRaw.fillRange(3, 19, 0xbb);
      final auth = parseOwnerRead(authRaw);
      expect(auth, isNotNull);
      expect(auth!.state, OwnerReadState.authenticated);
      expect(auth.result, BleAccessResult.accepted);
      expect(auth.bikeTag!.length, 16);

      final lockedRaw = Uint8List.fromList([0x01, 0x02, 18]);
      final locked = parseOwnerRead(lockedRaw);
      expect(locked, isNotNull);
      expect(locked!.state, OwnerReadState.locked);
      expect(locked.result, BleAccessResult.wrongOwnerProof);
    });

    test('parseAuthorizationRead decodes locked, authorization, pairing, authorized', () {
      final authChallenge = Uint8List(43)
        ..[0] = 0x01
        ..[1] = 0x01
        ..[2] = 0x00
        ..[3] = 0x00
        ..[4] = 0x09; // signerKeyId = 9
      authChallenge.setRange(5, 11, hexToBytes('a1b2c3d4e5f6'));
      authChallenge.fillRange(11, 27, 0x11);
      authChallenge.fillRange(27, 43, 0x22);

      final parsed = parseAuthorizationRead(authChallenge);
      expect(parsed, isNotNull);
      expect(parsed!.state, AuthorizationReadState.authorization);
      expect(parsed.signerKeyId, 9);
      expect(parsed.boardMacHex, 'a1b2c3d4e5f6');
      expect(parsed.challengeNonce!.length, 16);
      expect(parsed.bootNumber!.length, 16);

      final authorized = Uint8List(19)
        ..[0] = 0x01
        ..[1] = 0x03
        ..[2] = 0x01;
      authorized.fillRange(3, 19, 0xee);
      final authOk = parseAuthorizationRead(authorized);
      expect(authOk, isNotNull);
      expect(authOk!.state, AuthorizationReadState.authorized);
      expect(authOk.sessionTag!.length, 16);

      final rejected = Uint8List.fromList([0x01, 0x00, 35]);
      final rejParsed = parseAuthorizationRead(rejected);
      expect(rejParsed, isNotNull);
      expect(rejParsed!.result, BleAccessResult.certificateBadSignature);
      expect(rejParsed.result.isCertificateRefusal, isTrue);
    });

    test('builds exact 59B certificate request, 89B transcript, and 204B/220B auth writes', () {
      final msg59 = buildCertificateRequestMessage(
        protocol: 1,
        signerKeyId: 0x0102,
        boardMac6: hexToBytes('010203040506'),
        nonce32: Uint8List(32)..fillRange(0, 32, 0xaa),
        bootNumber16: Uint8List(16)..fillRange(0, 16, 0xbb),
      );
      expect(msg59.length, 59);
      expect(msg59.sublist(0, 5), [0x02, 0x02, 0x01, 0x01, 0x02]);
      expect(bytesToHex(msg59.sublist(5, 11)), '010203040506');

      final permCert = _makeFakePhoneCert(untilReset: false);
      final untilCert = _makeFakePhoneCert(untilReset: true);
      final sig64 = Uint8List(64)..fillRange(0, 64, 0x77);

      final transcript = buildAuthorizationSignedMessage(
        boardMac6: hexToBytes('aabbccddeeff'),
        bikeNonce16: Uint8List(16)..fillRange(0, 16, 1),
        phoneNonce16: Uint8List(16)..fillRange(0, 16, 2),
        challengeNonce16: Uint8List(16)..fillRange(0, 16, 3),
        certificateBytes: untilCert,
      );
      expect(transcript.length, 89);
      expect(transcript.sublist(0, 3), [0x03, 0x01, 0x01]);

      final androidPerm = buildAuthorizationRequest(
        certificateBytes: permCert,
        rawSignature64: sig64,
      );
      expect(androidPerm.length, 204);
      expect(androidPerm[0], 0x03);

      final androidUntil = buildAuthorizationRequest(
        certificateBytes: untilCert,
        rawSignature64: sig64,
      );
      expect(androidUntil.length, 220);
      expect(androidUntil[0], 0x43);

      final iosAssertion = buildAuthorizationRequest(
        certificateBytes: untilCert,
        rawSignature64: sig64,
        iosAuthenticatorData: Uint8List(37)..fillRange(0, 37, 0x11),
      );
      expect(iosAssertion.length, 2 + 155 + 37 + 64);
      expect(iosAssertion[0], 0xC3);
      expect(iosAssertion[1], 37);
    });

    test('hkdfSha256 matches RFC 5869 Test Case 1', () {
      final ikm = hexToBytes('0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b');
      final salt = hexToBytes('000102030405060708090a0b0c');
      final info = hexToBytes('f0f1f2f3f4f5f6f7f8f9');
      final okm = hkdfSha256(ikm: ikm, salt: salt, info: info, length: 42);
      expect(
        bytesToHex(okm),
        '3cb25f25faacd57a90434f64d0362f2a'
        '2d2d0a90cf1a5a4c5db02d56ecc4c5bf'
        '34007208d5b887185865',
      );
    });

    test('splitForMtu chunks accurately using min(mtu - 3, 512)', () {
      final payload = Uint8List.fromList(List<int>.generate(220, (i) => i & 0xFF));
      final chunks = splitForMtu(payload, mtu: 103); // 100B chunks
      expect(chunks.length, 3);
      expect(chunks[0].length, 100);
      expect(chunks[1].length, 100);
      expect(chunks[2].length, 20);
    });
  });
}
