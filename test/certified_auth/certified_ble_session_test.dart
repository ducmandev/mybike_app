import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_logger.dart';
import 'package:mybike_app/core/certified_auth/certified_auth_models.dart';
import 'package:mybike_app/core/certified_auth/certified_ble_session.dart';
import 'package:mybike_app/core/certified_auth/hardware_key_channel.dart';

class _MockBleTransport implements CertifiedBleTransport {
  _MockBleTransport({
    this.mtu = 517,
    required this.characteristics,
    this.services = const <String>{},
  });

  @override
  final String deviceId = 'AA:BB:CC:DD:EE:FF';
  @override
  final String deviceName = 'dat.bik3';
  @override
  final int mtu;

  final Map<String, List<String>> characteristics;
  final Set<String> services;

  final Map<String, Queue<Uint8List>> _readQueues = <String, Queue<Uint8List>>{};
  final List<({String uuid, Uint8List bytes})> writes = [];
  void Function(String uuid, Uint8List value)? onWrite;

  void enqueueRead(String uuid, Uint8List value) {
    _readQueues
        .putIfAbsent(uuid.toLowerCase(), () => Queue<Uint8List>())
        .addLast(Uint8List.fromList(value));
  }

  @override
  bool hasCharacteristic(String uuid) =>
      characteristics.containsKey(uuid.toLowerCase());

  @override
  bool hasService(String serviceUuid) =>
      services.contains(serviceUuid.toLowerCase());

  @override
  List<String> characteristicProperties(String uuid) =>
      characteristics[uuid.toLowerCase()] ?? const <String>[];

  @override
  Map<String, List<String>> listCharacteristics() =>
      Map<String, List<String>>.from(characteristics);

  @override
  Future<Uint8List> readCharacteristic(String uuid) async {
    final queue = _readQueues[uuid.toLowerCase()];
    if (queue == null || queue.isEmpty) {
      throw StateError('No queued read response for $uuid');
    }
    return queue.removeFirst();
  }

  @override
  Future<void> writeCharacteristic(
    String uuid,
    Uint8List value, {
    bool withoutResponse = false,
  }) async {
    final copy = Uint8List.fromList(value);
    writes.add((uuid: uuid.toLowerCase(), bytes: copy));
    onWrite?.call(uuid.toLowerCase(), copy);
  }
}

class _FakeKeyService implements HardwareKeyService {
  static final Uint8List _pub65 = Uint8List(65)
    ..[0] = 0x04
    ..fillRange(1, 65, 0x22);
  static final Uint8List _sig64 = Uint8List(64)..fillRange(0, 64, 0x77);
  static final Uint8List _derSig = Uint8List.fromList([
    0x30, 0x44,
    0x02, 0x20, ...List<int>.filled(32, 0x77),
    0x02, 0x20, ...List<int>.filled(32, 0x77),
  ]);

  Uint8List? lastPayload;

  @override
  Future<HardwareKeyInfo> generateKey({
    String alias = kDefaultCertifiedKeyAlias,
    Uint8List? challenge,
    String? challengeBase64,
  }) async =>
      getKeyInfo(alias: alias);

  @override
  Future<HardwareKeyInfo> getKeyInfo({
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    return HardwareKeyInfo(
      exists: true,
      alias: alias,
      publicKeySpkiBase64: base64Encode(
        Uint8List.fromList([...kP256SpkiPrefix, ..._pub65]),
      ),
      publicKeyUncompressedHex: bytesToHex(_pub65),
      securityLevel: 'STRONGBOX',
    );
  }

  @override
  Future<HardwareSignature> signPayload({
    required Uint8List payload,
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    lastPayload = Uint8List.fromList(payload);
    return HardwareSignature(
      derSignatureBase64: base64Encode(_derSig),
      rawSignature64Base64: base64Encode(_sig64),
      rawSignature64Hex: bytesToHex(_sig64),
    );
  }

  @override
  Future<bool> deleteKey({String alias = kDefaultCertifiedKeyAlias}) async => true;
}

Uint8List _buildCertBytes({
  int signerKeyId = 4,
  String boardMacHex = 'aabbccddeeff',
  String bootNumberHex = '00112233445566778899aabbccddeeff',
}) {
  final out = Uint8List(kPhoneCertificateUntilResetBytes);
  out[0] = kSignedPhoneCertificateTag;
  out[1] = 0x02;
  out[2] = (signerKeyId >> 8) & 0xFF;
  out[3] = signerKeyId & 0xFF;
  out.setRange(4, 10, hexToBytes(boardMacHex));
  out[10] = 0x04;
  out.fillRange(11, 75, 0x22);
  out.setRange(75, 91, hexToBytes(bootNumberHex));
  out.fillRange(91, 155, 0x99);
  return out;
}

void main() {
  group('CertifiedBleSession', () {
    test('inspectBikeProtocol reads d1da175e and detects v1.15.1 certified vs v1.15.0 legacy', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);

      final certifiedTransport = _MockBleTransport(
        characteristics: {
          CertifiedGatt.firmwareVersionChar: ['read'],
          CertifiedGatt.ownerChar: ['read', 'write'],
          CertifiedGatt.certifiedAuthorizationChar: ['read', 'write'],
        },
        services: {CertifiedGatt.authService, CertifiedGatt.fastOtaService},
      )..enqueueRead(
          CertifiedGatt.firmwareVersionChar,
          Uint8List.fromList(utf8.encode('1.15.1')),
        );

      final session = CertifiedBleSession(
        transport: certifiedTransport,
        hardwareKeyService: _FakeKeyService(),
        logger: logger,
        lockedRetryDelay: Duration.zero,
      );

      final status = await session.inspectBikeProtocol();
      expect(status.ok, isTrue);
      expect(status.firmwareVersion, '1.15.1');
      expect(status.protocol, AccessProtocol.certified);
      expect(status.hasOwnerCharacteristic, isTrue);
      expect(status.hasCertifiedAuthCharacteristic, isTrue);
      expect(status.hasFastOtaService, isTrue);

      final legacyTransport = _MockBleTransport(
        characteristics: {
          CertifiedGatt.firmwareVersionChar: ['read'],
          CertifiedGatt.legacyAppAuthChar: ['read', 'write'],
        },
      )..enqueueRead(
          CertifiedGatt.firmwareVersionChar,
          Uint8List.fromList(utf8.encode('1.15.0')),
        );

      final legacySession = CertifiedBleSession(
        transport: legacyTransport,
        hardwareKeyService: _FakeKeyService(),
        logger: logger,
        lockedRetryDelay: Duration.zero,
      );
      final legacyStatus = await legacySession.inspectBikeProtocol();
      expect(legacyStatus.protocol, AccessProtocol.legacy);
      expect(legacyStatus.hasOwnerCharacteristic, isFalse);
      expect(legacyStatus.hasLegacyAuthCharacteristic, isTrue);
    });

    test('runLimitedModeOwnerAuth handles locked retry, verifies bikeTag, and rejects wrong password', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);

      const password = 'my-owner-pass';
      final pwdBytes = Uint8List.fromList(utf8.encode(password));
      final bikeNonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 10));

      final transport = _MockBleTransport(
        characteristics: {
          CertifiedGatt.ownerChar: ['read', 'write'],
          CertifiedGatt.certifiedAuthorizationChar: ['read', 'write'],
        },
      );

      // First read returns locked, second returns challenge.
      transport.enqueueRead(
        CertifiedGatt.ownerChar,
        Uint8List.fromList([0x01, 0x02, 0x00]),
      );
      final challengeFrame = Uint8List(19)
        ..[0] = 0x01
        ..[1] = 0x00
        ..[2] = 0x00
        ..setRange(3, 19, bikeNonce);
      transport.enqueueRead(CertifiedGatt.ownerChar, challengeFrame);

      // When proof is written, verify phoneTag and enqueue matching authenticated reply.
      transport.onWrite = (uuid, written) {
        if (uuid == CertifiedGatt.ownerChar) {
          final phoneNonce = written.sublist(0, 16);
          final phoneTag = written.sublist(16, 32);
          final expectedPhoneTag = computeOwnerTag(
            label: 'DBowner-phone',
            passwordBytes: pwdBytes,
            bikeNonce16: bikeNonce,
            phoneNonce16: phoneNonce,
          );
          if (constantTimeEquals(phoneTag, expectedPhoneTag)) {
            final bikeTag = computeOwnerTag(
              label: 'DBowner-bike',
              passwordBytes: pwdBytes,
              bikeNonce16: bikeNonce,
              phoneNonce16: phoneNonce,
            );
            final okReply = Uint8List(19)
              ..[0] = 0x01
              ..[1] = 0x01
              ..[2] = BleAccessResult.accepted.code
              ..setRange(3, 19, bikeTag);
            transport.enqueueRead(CertifiedGatt.ownerChar, okReply);
          } else {
            transport.enqueueRead(
              CertifiedGatt.ownerChar,
              Uint8List.fromList([0x01, 0x02, BleAccessResult.wrongOwnerProof.code]),
            );
          }
        }
      };

      final session = CertifiedBleSession(
        transport: transport,
        hardwareKeyService: _FakeKeyService(),
        logger: logger,
        random: Random(42),
        lockedRetryDelay: Duration.zero,
      );

      final okStatus = await session.runLimitedModeOwnerAuth(ownerPassword: password);
      expect(okStatus.ok, isTrue);
      expect(okStatus.mode, CertifiedAuthMode.limited);
      expect(okStatus.lastResult, BleAccessResult.accepted);
      expect(session.lastBikeNonce, bikeNonce);
      expect(session.lastPhoneNonce?.length, 16);

      // Now test wrong password rejection -> WrongOwnerProof (18).
      transport.enqueueRead(CertifiedGatt.ownerChar, challengeFrame);
      final failStatus =
          await session.runLimitedModeOwnerAuth(ownerPassword: 'wrong-pass');
      expect(failStatus.ok, isFalse);
      expect(failStatus.error?.code, 'WrongOwnerProof');
      expect(failStatus.lastResult, BleAccessResult.wrongOwnerProof);
    });

    test('runFullModeCertifiedAuth chains Limited Mode -> chunks 220B packet -> verifies HKDF sessionTag', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final keyService = _FakeKeyService();

      const password = 'owner-secret-password';
      final pwdBytes = Uint8List.fromList(utf8.encode(password));
      final bikeNonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final challengeNonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 50));
      final boardMac = hexToBytes('aabbccddeeff');
      final bootNumber = hexToBytes('00112233445566778899aabbccddeeff');
      final certBytes = _buildCertBytes(
        signerKeyId: 4,
        boardMacHex: 'aabbccddeeff',
        bootNumberHex: '00112233445566778899aabbccddeeff',
      );

      // Use small MTU=103 -> 100B chunks so 220B packet splits into 3 chunks!
      final transport = _MockBleTransport(
        mtu: 103,
        characteristics: {
          CertifiedGatt.ownerChar: ['read', 'write'],
          CertifiedGatt.certifiedAuthorizationChar: ['read', 'write'],
        },
      );

      // Queue Limited Mode challenge.
      transport.enqueueRead(
        CertifiedGatt.ownerChar,
        Uint8List(19)
          ..[0] = 0x01
          ..[1] = 0x00
          ..[2] = 0x00
          ..setRange(3, 19, bikeNonce),
      );

      // Queue Full Mode 43B challenge.
      final authChallenge = Uint8List(43)
        ..[0] = 0x01
        ..[1] = 0x01
        ..[2] = 0x00
        ..[3] = 0x00
        ..[4] = 0x04 // signerKeyId = 4
        ..setRange(5, 11, boardMac)
        ..setRange(11, 27, challengeNonce)
        ..setRange(27, 43, bootNumber);
      transport.enqueueRead(
        CertifiedGatt.certifiedAuthorizationChar,
        authChallenge,
      );

      Uint8List? capturedPhoneNonce;
      final fullWriteAccumulator = BytesBuilder();

      transport.onWrite = (uuid, chunk) {
        if (uuid == CertifiedGatt.ownerChar) {
          capturedPhoneNonce = chunk.sublist(0, 16);
          final bikeTag = computeOwnerTag(
            label: 'DBowner-bike',
            passwordBytes: pwdBytes,
            bikeNonce16: bikeNonce,
            phoneNonce16: capturedPhoneNonce!,
          );
          transport.enqueueRead(
            CertifiedGatt.ownerChar,
            Uint8List(19)
              ..[0] = 0x01
              ..[1] = 0x01
              ..[2] = 0x01
              ..setRange(3, 19, bikeTag),
          );
        } else if (uuid == CertifiedGatt.certifiedAuthorizationChar) {
          fullWriteAccumulator.add(chunk);
          if (fullWriteAccumulator.length == 220) {
            final transcript = buildAuthorizationSignedMessage(
              boardMac6: boardMac,
              bikeNonce16: bikeNonce,
              phoneNonce16: capturedPhoneNonce!,
              challengeNonce16: challengeNonce,
              certificateBytes: certBytes,
            );
            final derived = deriveCertifiedSession(
              passwordBytes: pwdBytes,
              authTranscript89: transcript,
            );
            transport.enqueueRead(
              CertifiedGatt.certifiedAuthorizationChar,
              Uint8List(19)
                ..[0] = 0x01
                ..[1] = 0x03
                ..[2] = BleAccessResult.accepted.code
                ..setRange(3, 19, derived.sessionTag),
            );
          }
        }
      };

      final session = CertifiedBleSession(
        transport: transport,
        hardwareKeyService: keyService,
        logger: logger,
        random: Random(7),
        lockedRetryDelay: Duration.zero,
      );

      final lim = await session.runLimitedModeOwnerAuth(ownerPassword: password);
      expect(lim.ok, isTrue);

      final full = await session.runFullModeCertifiedAuth(
        phoneCertificateBytes: certBytes,
      );
      expect(full.ok, isTrue);
      expect(full.mode, CertifiedAuthMode.full);
      expect(full.sessionKey?.length, 32);
      expect(full.sessionTag?.length, 16);
      expect(keyService.lastPayload?.length, 89);

      final authWrites = transport.writes
          .where((w) => w.uuid == CertifiedGatt.certifiedAuthorizationChar)
          .toList();
      expect(authWrites.length, 3); // 100 + 100 + 20 = 220B
      expect(fullWriteAccumulator.toBytes()[0], 0x43); // 0x03 | 0x40 (155B cert)
    });

    test('runFullModeCertifiedAuth reports CertificateBadSignature, StaleChallenge, and NotAllowed', () async {
      final logger = CertifiedAuthLogger(enableFilePersistence: false);
      addTearDown(logger.dispose);
      final certBytes = _buildCertBytes();

      Future<CertifiedBleStatus> runWithBikeError(BleAccessResult bikeErr) async {
        final transport = _MockBleTransport(
          characteristics: {
            CertifiedGatt.certifiedAuthorizationChar: ['read', 'write'],
          },
        );
        final challenge = Uint8List(43)
          ..[0] = 0x01
          ..[1] = 0x01
          ..[2] = 0x00
          ..[3] = 0x00
          ..[4] = 0x04
          ..setRange(5, 11, hexToBytes('aabbccddeeff'))
          ..fillRange(11, 27, 0x33)
          ..setRange(27, 43, hexToBytes('00112233445566778899aabbccddeeff'));
        transport.enqueueRead(CertifiedGatt.certifiedAuthorizationChar, challenge);
        transport.enqueueRead(
          CertifiedGatt.certifiedAuthorizationChar,
          Uint8List.fromList([0x01, 0x00, bikeErr.code]),
        );

        final session = CertifiedBleSession(
          transport: transport,
          hardwareKeyService: _FakeKeyService(),
          logger: logger,
          lockedRetryDelay: Duration.zero,
        );
        return session.runFullModeCertifiedAuth(phoneCertificateBytes: certBytes);
      }

      final badSig = await runWithBikeError(BleAccessResult.certificateBadSignature);
      expect(badSig.ok, isFalse);
      expect(badSig.error?.code, 'CertificateBadSignature');
      expect(badSig.lastResult, BleAccessResult.certificateBadSignature);

      final stale = await runWithBikeError(BleAccessResult.staleChallenge);
      expect(stale.ok, isFalse);
      expect(stale.error?.code, 'StaleChallenge');

      final notAllowed = await runWithBikeError(BleAccessResult.notAllowed);
      expect(notAllowed.ok, isFalse);
      expect(notAllowed.error?.code, 'NotAllowed');
    });
  });
}
