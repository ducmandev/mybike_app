// Isolated BLE diagnostic runner for Dat Bike v1.15.1 Certified Auth Lab.
//
// Strictly isolated:
// - Does NOT import or mutate BleController or BleLogger.
// - Uses an abstract [CertifiedBleTransport] (plus a direct
//   [FlutterBlueCertifiedTransport] wrapping `flutter_blue_plus` device &
//   discovered characteristics) so unit tests run cleanly with mock transports.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'certified_auth_logger.dart';
import 'certified_auth_models.dart';
import 'hardware_key_channel.dart';

/// Abstract BLE transport for [CertifiedBleSession] (mockable in unit tests).
abstract class CertifiedBleTransport {
  String get deviceId;
  String get deviceName;
  int get mtu;

  bool hasCharacteristic(String uuid);
  bool hasService(String serviceUuid);
  List<String> characteristicProperties(String uuid);
  Map<String, List<String>> listCharacteristics();

  Future<Uint8List> readCharacteristic(String uuid);
  Future<void> writeCharacteristic(
    String uuid,
    Uint8List value, {
    bool withoutResponse = false,
  });
}

/// Concrete [CertifiedBleTransport] operating directly on a connected
/// `flutter_blue_plus` [BluetoothDevice] and its discovered characteristics,
/// without invoking any legacy [BleController] authentication methods.
class FlutterBlueCertifiedTransport implements CertifiedBleTransport {
  FlutterBlueCertifiedTransport({
    required this.device,
    required List<BluetoothCharacteristic> characteristics,
    this.mtuOverride,
  })  : _charMap = <String, BluetoothCharacteristic>{
          for (final c in characteristics) c.uuid.str.toLowerCase(): c,
        },
        _serviceUuids = <String>{
          for (final c in characteristics) c.serviceUuid.str.toLowerCase(),
        };

  final BluetoothDevice device;
  final int? mtuOverride;
  final Map<String, BluetoothCharacteristic> _charMap;
  final Set<String> _serviceUuids;

  @override
  String get deviceId => device.remoteId.str;

  @override
  String get deviceName =>
      device.platformName.isNotEmpty ? device.platformName : device.remoteId.str;

  @override
  int get mtu => mtuOverride ?? (device.mtuNow > 0 ? device.mtuNow : 23);

  @override
  bool hasCharacteristic(String uuid) =>
      _charMap.containsKey(uuid.toLowerCase());

  @override
  bool hasService(String serviceUuid) =>
      _serviceUuids.contains(serviceUuid.toLowerCase());

  @override
  List<String> characteristicProperties(String uuid) {
    final c = _charMap[uuid.toLowerCase()];
    if (c == null) return const <String>[];
    return _describeProperties(c.properties);
  }

  @override
  Map<String, List<String>> listCharacteristics() {
    return <String, List<String>>{
      for (final entry in _charMap.entries)
        entry.key: _describeProperties(entry.value.properties),
    };
  }

  @override
  Future<Uint8List> readCharacteristic(String uuid) async {
    final c = _charMap[uuid.toLowerCase()];
    if (c == null) {
      throw CertifiedBleError(
        code: 'MISSING_CHARACTERISTIC',
        message: 'BLE characteristic $uuid not found on device $deviceId.',
      );
    }
    final bytes = await c.read();
    return Uint8List.fromList(bytes);
  }

  @override
  Future<void> writeCharacteristic(
    String uuid,
    Uint8List value, {
    bool withoutResponse = false,
  }) async {
    final c = _charMap[uuid.toLowerCase()];
    if (c == null) {
      throw CertifiedBleError(
        code: 'MISSING_CHARACTERISTIC',
        message: 'BLE characteristic $uuid not found on device $deviceId.',
      );
    }
    await c.write(value, withoutResponse: withoutResponse);
  }

  static List<String> _describeProperties(CharacteristicProperties p) {
    final props = <String>[];
    if (p.read) props.add('read');
    if (p.write) props.add('write');
    if (p.writeWithoutResponse) props.add('writeWithoutResponse');
    if (p.notify) props.add('notify');
    if (p.indicate) props.add('indicate');
    return List<String>.unmodifiable(props);
  }
}

/// Isolated diagnostic runner for Dat Bike v1.15.1 Certified BLE Access flows:
/// - `inspectBikeProtocol()`
/// - `runLimitedModeOwnerAuth()` (`authenticateOwner`, Module 1136)
/// - `runFullModeCertifiedAuth()` (`authorizeFullMode`, Module 1136)
class CertifiedBleSession {
  CertifiedBleSession({
    required this.transport,
    required this.hardwareKeyService,
    required this.logger,
    this.defaultKeyAlias = kDefaultCertifiedKeyAlias,
    Random? random,
    this.lockedRetryDelay = const Duration(milliseconds: 1000),
    this.maxReadAttempts = 4,
  }) : _random = random ?? Random.secure();

  final CertifiedBleTransport transport;
  final HardwareKeyService hardwareKeyService;
  final CertifiedAuthLogger logger;
  final String defaultKeyAlias;
  final Random _random;
  final Duration lockedRetryDelay;
  final int maxReadAttempts;

  String? _lastFirmwareVersion;
  Uint8List? _lastBikeNonce;
  Uint8List? _lastPhoneNonce;
  Uint8List? _lastOwnerPasswordBytes;
  AuthorizationReadFrame? _lastAuthorizationChallenge;

  String? get lastFirmwareVersion => _lastFirmwareVersion;
  Uint8List? get lastBikeNonce =>
      _lastBikeNonce == null ? null : Uint8List.fromList(_lastBikeNonce!);
  Uint8List? get lastPhoneNonce =>
      _lastPhoneNonce == null ? null : Uint8List.fromList(_lastPhoneNonce!);
  AuthorizationReadFrame? get lastAuthorizationChallenge =>
      _lastAuthorizationChallenge;

  // ==================== 1. INSPECT BIKE PROTOCOL & GATT ====================

  /// Reads firmware version (`d1da175e`), determines [AccessProtocol] via
  /// [selectAccessProtocol], and inspects available Auth / OTA GATT
  /// characteristics and their properties.
  Future<CertifiedBleStatus> inspectBikeProtocol() async {
    const step = 'ble_inspect_protocol';
    final sw = Stopwatch()..start();

    final discovered = transport.listCharacteristics();
    final hasOwner = transport.hasCharacteristic(CertifiedGatt.ownerChar);
    final hasCertAuth = transport
        .hasCharacteristic(CertifiedGatt.certifiedAuthorizationChar);
    final hasLegacyAuth =
        transport.hasCharacteristic(CertifiedGatt.legacyAppAuthChar) ||
            transport.hasCharacteristic(CertifiedGatt.legacyAuthorizationChar);
    final hasFastOta = transport.hasService(CertifiedGatt.fastOtaService);

    logger.info(
      CertifiedLogCategory.ble,
      step,
      'Inspecting BLE GATT table on ${transport.deviceName} (${transport.deviceId}, mtu=${transport.mtu}).',
      data: <String, dynamic>{
        'deviceId': transport.deviceId,
        'deviceName': transport.deviceName,
        'mtu': transport.mtu,
        'totalCharacteristics': discovered.length,
        'hasOwnerChar_02bf5f92': hasOwner,
        'hasCertifiedAuthChar_c01675ec': hasCertAuth,
        'hasLegacyAuthChars': hasLegacyAuth,
        'hasFastOtaService_5b6d1069': hasFastOta,
        'ownerProps': transport.characteristicProperties(CertifiedGatt.ownerChar),
        'certifiedAuthProps': transport
            .characteristicProperties(CertifiedGatt.certifiedAuthorizationChar),
        'firmwareVersionProps': transport
            .characteristicProperties(CertifiedGatt.firmwareVersionChar),
      },
    );

    String? firmwareVersion;
    CertifiedBleError? readError;
    if (transport.hasCharacteristic(CertifiedGatt.firmwareVersionChar)) {
      try {
        final rawFw =
            await transport.readCharacteristic(CertifiedGatt.firmwareVersionChar);
        firmwareVersion = utf8.decode(rawFw, allowMalformed: true).trim();
        _lastFirmwareVersion = firmwareVersion;
        logger.info(
          CertifiedLogCategory.ble,
          step,
          'Read FIRMWARE_VERSION (d1da175e) = "$firmwareVersion" (${rawFw.length}B).',
          data: <String, dynamic>{
            'uuid': CertifiedGatt.firmwareVersionChar,
            'rawHex': CertifiedAuthLogger.formatHex(rawFw),
            'firmwareVersion': firmwareVersion,
          },
        );
      } catch (e, st) {
        readError = CertifiedBleError(
          code: 'READ_FIRMWARE_FAILED',
          message: 'Failed to read d1da175e firmware version: $e',
        );
        logger.error(
          step,
          readError.message,
          category: CertifiedLogCategory.error,
          err: e,
          stackTrace: st,
        );
      }
    } else {
      logger.warn(
        CertifiedLogCategory.ble,
        step,
        'FIRMWARE_VERSION characteristic (d1da175e) not present in GATT table.',
      );
    }

    final protocol = selectAccessProtocol(firmwareVersion);
    sw.stop();

    final summary =
        'FW=${firmwareVersion ?? 'unknown'} -> protocol=${protocol.name} '
        '(owner02bf=$hasOwner, certAuthC016=$hasCertAuth, legacyAuth=$hasLegacyAuth, fastOta=$hasFastOta).';

    logger.info(
      CertifiedLogCategory.protocol,
      step,
      summary,
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'firmwareVersion': firmwareVersion,
        'protocol': protocol.name,
        'minCertifiedVersion': certifiedAccessMinVersion,
        'hasOwnerCharacteristic': hasOwner,
        'hasCertifiedAuthCharacteristic': hasCertAuth,
        'hasLegacyAuthCharacteristic': hasLegacyAuth,
        'hasFastOtaService': hasFastOta,
      },
    );

    return CertifiedBleStatus(
      firmwareVersion: firmwareVersion,
      protocol: protocol,
      mode: CertifiedAuthMode.none,
      summary: summary,
      hasOwnerCharacteristic: hasOwner,
      hasCertifiedAuthCharacteristic: hasCertAuth,
      hasLegacyAuthCharacteristic: hasLegacyAuth,
      hasFastOtaService: hasFastOta,
      discoveredCharacteristics: discovered,
      error: readError,
    );
  }

  // ==================== 2. READ AUTH CHALLENGE HELPER ====================

  /// Reads and parses `CERTIFIED_AUTHORIZATION_CHARACTERISTIC_UUID` (`c01675ec`).
  /// Useful for inspecting `signerKeyId`, `boardMac`, `challengeNonce`, and `bootNumber`.
  Future<AuthorizationReadFrame?> readAuthorizationChallenge() async {
    const step = 'ble_read_auth_challenge';
    if (!transport.hasCharacteristic(CertifiedGatt.certifiedAuthorizationChar)) {
      logger.warn(
        CertifiedLogCategory.ble,
        step,
        'CERTIFIED_AUTHORIZATION characteristic (c01675ec) not present.',
      );
      return null;
    }

    final raw = await transport
        .readCharacteristic(CertifiedGatt.certifiedAuthorizationChar);
    final frame = parseAuthorizationRead(raw);
    logger.info(
      CertifiedLogCategory.ble,
      step,
      frame == null
          ? 'Read c01675ec (${raw.length}B) — failed to parse AuthorizationReadFrame.'
          : 'Read c01675ec (${raw.length}B) -> state=${frame.state.name}, result=${frame.result.wireName}.',
      data: <String, dynamic>{
        'uuid': CertifiedGatt.certifiedAuthorizationChar,
        'rawHex': CertifiedAuthLogger.formatHex(raw),
        if (frame != null) 'parsed': frame.toJson(),
      },
    );
    if (frame != null) {
      _lastAuthorizationChallenge = frame;
    }
    return frame;
  }

  // ==================== 3. LIMITED MODE OWNER AUTH ====================

  /// Executes Dat Bike v1.15.1 Limited Mode owner authentication (`authenticateOwner`,
  /// Module 1136) over `OWNER_CHARACTERISTIC_UUID` (`02bf5f92`), logging every
  /// read/write frame hex and parsed bike status without leaking plaintext password.
  Future<CertifiedBleStatus> runLimitedModeOwnerAuth({
    required String ownerPassword,
  }) async {
    const step = 'ble_limited_owner_auth';
    final sw = Stopwatch()..start();
    final protocol = selectAccessProtocol(_lastFirmwareVersion);

    if (!transport.hasCharacteristic(CertifiedGatt.ownerChar)) {
      sw.stop();
      const err = CertifiedBleError(
        code: 'MISSING_CHARACTERISTIC',
        message:
            'OWNER_CHARACTERISTIC_UUID (02bf5f92) is missing. Bike firmware may be < 1.15.1.',
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(protocol: protocol, error: err);
    }

    final pwdBytes = Uint8List.fromList(utf8.encode(ownerPassword));
    if (pwdBytes.isEmpty || pwdBytes.length > kOwnerPasswordMaxBytes) {
      sw.stop();
      final err = CertifiedBleError(
        code: 'INVALID_PASSWORD_LENGTH',
        message:
            'Owner password must be 1..$kOwnerPasswordMaxBytes UTF-8 bytes (got ${pwdBytes.length}B).',
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(protocol: protocol, error: err);
    }

    // Step 1: Read OWNER challenge (retrying if locked up to maxReadAttempts).
    OwnerReadFrame? challengeFrame;
    for (var attempt = 1; attempt <= maxReadAttempts; attempt++) {
      final raw = await transport.readCharacteristic(CertifiedGatt.ownerChar);
      final parsed = parseOwnerRead(raw);
      logger.info(
        CertifiedLogCategory.ble,
        step,
        'Read 02bf5f92 attempt $attempt/$maxReadAttempts (${raw.length}B) -> '
        '${parsed == null ? 'MALFORMED' : 'state=${parsed.state.name}, result=${parsed.result.wireName}'}.',
        data: <String, dynamic>{
          'attempt': attempt,
          'uuid': CertifiedGatt.ownerChar,
          'rawHex': CertifiedAuthLogger.formatHex(raw),
          if (parsed != null) 'parsed': parsed.toJson(),
        },
      );

      if (parsed == null) {
        sw.stop();
        final err = CertifiedBleError(
          code: 'MALFORMED_OWNER_READ',
          message: 'Failed to parse OwnerReadFrame (${raw.length}B).',
          details: <String, dynamic>{'rawHex': CertifiedAuthLogger.formatHex(raw)},
        );
        logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
        return _statusFromError(protocol: protocol, error: err);
      }

      if (parsed.state == OwnerReadState.authenticated) {
        sw.stop();
        const summary =
            'Vehicle reported OwnerReadState.authenticated (already in Limited Mode).';
        logger.info(
          CertifiedLogCategory.ble,
          step,
          summary,
          durationMs: sw.elapsedMilliseconds,
          data: parsed.toJson(),
        );
        return CertifiedBleStatus(
          firmwareVersion: _lastFirmwareVersion,
          protocol: protocol,
          mode: CertifiedAuthMode.limited,
          lastResult: parsed.result,
          summary: summary,
          hasOwnerCharacteristic: true,
          hasCertifiedAuthCharacteristic: transport
              .hasCharacteristic(CertifiedGatt.certifiedAuthorizationChar),
          discoveredCharacteristics: transport.listCharacteristics(),
        );
      }

      if (parsed.state == OwnerReadState.challenge) {
        challengeFrame = parsed;
        break;
      }

      // state == locked -> pause 1000ms (WRONG_OWNER_PROOF_PAUSE_MS) and retry.
      if (attempt < maxReadAttempts) {
        logger.warn(
          CertifiedLogCategory.ble,
          step,
          'Owner auth characteristic is locked (result=${parsed.result.wireName}); waiting ${lockedRetryDelay.inMilliseconds}ms before retry.',
        );
        if (lockedRetryDelay > Duration.zero) {
          await Future<void>.delayed(lockedRetryDelay);
        }
      }
    }

    if (challengeFrame == null || challengeFrame.bikeNonce == null) {
      sw.stop();
      const err = CertifiedBleError(
        code: 'OWNER_LOCKED',
        message: 'Owner characteristic remained locked after retries.',
        accessResult: BleAccessResult.notAllowed,
        rawResultCode: 19,
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(
        protocol: protocol,
        error: err,
        lastResult: BleAccessResult.notAllowed,
      );
    }

    // Step 2: Generate 16B phoneNonce, build 32B owner proof, chunk-write 02bf5f92.
    final bikeNonce = challengeFrame.bikeNonce!;
    final phoneNonce = _randomBytes(16);
    final proof32 = buildOwnerProof(
      passwordBytes: pwdBytes,
      bikeNonce16: bikeNonce,
      phoneNonce16: phoneNonce,
    );
    final expectedBikeTag = computeOwnerTag(
      label: 'DBowner-bike',
      passwordBytes: pwdBytes,
      bikeNonce16: bikeNonce,
      phoneNonce16: phoneNonce,
    );

    final chunks = splitForMtu(proof32, mtu: transport.mtu);
    logger.info(
      CertifiedLogCategory.ble,
      step,
      'Writing 32B owner proof (phoneNonce || phoneTag) to 02bf5f92 in ${chunks.length} chunk(s).',
      data: <String, dynamic>{
        'uuid': CertifiedGatt.ownerChar,
        'bikeNonceHex': bytesToHex(bikeNonce),
        'phoneNonceHex': bytesToHex(phoneNonce),
        'proof32Hex': CertifiedAuthLogger.formatHex(proof32),
        'expectedBikeTagHex': bytesToHex(expectedBikeTag),
        'chunkCount': chunks.length,
        'ownerPassword': ownerPassword, // redacted automatically by logger
      },
    );

    for (var i = 0; i < chunks.length; i++) {
      await transport.writeCharacteristic(CertifiedGatt.ownerChar, chunks[i]);
      logger.debug(
        CertifiedLogCategory.ble,
        '${step}_write_chunk',
        'Wrote chunk ${i + 1}/${chunks.length} (${chunks[i].length}B) to 02bf5f92.',
        data: <String, dynamic>{
          'chunkIndex': i,
          'hex': CertifiedAuthLogger.formatHex(chunks[i]),
        },
      );
    }

    // Step 3: Read verification answer from 02bf5f92.
    final replyRaw = await transport.readCharacteristic(CertifiedGatt.ownerChar);
    final reply = parseOwnerRead(replyRaw);
    sw.stop();

    logger.info(
      CertifiedLogCategory.ble,
      step,
      'Read 02bf5f92 reply (${replyRaw.length}B) -> '
      '${reply == null ? 'MALFORMED' : 'state=${reply.state.name}, result=${reply.result.wireName}'}.',
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'rawHex': CertifiedAuthLogger.formatHex(replyRaw),
        if (reply != null) 'parsed': reply.toJson(),
      },
    );

    if (reply == null) {
      final err = CertifiedBleError(
        code: 'MALFORMED_OWNER_REPLY',
        message: 'Failed to parse OwnerReadFrame reply (${replyRaw.length}B).',
        details: <String, dynamic>{
          'rawHex': CertifiedAuthLogger.formatHex(replyRaw),
        },
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(protocol: protocol, error: err);
    }

    if (reply.state == OwnerReadState.authenticated && reply.bikeTag != null) {
      final tagMatches = constantTimeEquals(reply.bikeTag!, expectedBikeTag);
      if (!tagMatches) {
        final err = CertifiedBleError(
          code: 'BIKE_TAG_MISMATCH',
          message:
              'Vehicle reported authenticated, but returned bikeTag did not match expected HMAC-SHA256.',
          accessResult: reply.result,
          rawResultCode: reply.rawResultCode,
          details: <String, dynamic>{
            'receivedBikeTagHex': bytesToHex(reply.bikeTag!),
            'expectedBikeTagHex': bytesToHex(expectedBikeTag),
          },
        );
        logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
        return _statusFromError(
          protocol: protocol,
          error: err,
          lastResult: reply.result,
        );
      }

      // Persist handshake materials in memory for subsequent Full Mode auth.
      _lastBikeNonce = Uint8List.fromList(bikeNonce);
      _lastPhoneNonce = Uint8List.fromList(phoneNonce);
      _lastOwnerPasswordBytes = Uint8List.fromList(pwdBytes);

      const summary =
          'Limited Mode owner authentication succeeded (bikeTag verified).';
      logger.info(
        CertifiedLogCategory.protocol,
        step,
        summary,
        durationMs: sw.elapsedMilliseconds,
      );
      return CertifiedBleStatus(
        firmwareVersion: _lastFirmwareVersion,
        protocol: protocol,
        mode: CertifiedAuthMode.limited,
        lastResult: reply.result,
        summary: summary,
        hasOwnerCharacteristic: true,
        hasCertifiedAuthCharacteristic: transport
            .hasCharacteristic(CertifiedGatt.certifiedAuthorizationChar),
        discoveredCharacteristics: transport.listCharacteristics(),
      );
    }

    final err = CertifiedBleError(
      code: reply.result.wireName,
      message:
          'Limited Mode owner authentication rejected: ${reply.result.wireName} (${reply.rawResultCode}) — ${reply.result.description}.',
      accessResult: reply.result,
      rawResultCode: reply.rawResultCode,
      details: reply.toJson(),
    );
    logger.error(
      step,
      err.message,
      durationMs: sw.elapsedMilliseconds,
      data: err.toJson(),
    );
    return _statusFromError(
      protocol: protocol,
      error: err,
      lastResult: reply.result,
    );
  }

  // ==================== 4. FULL MODE CERTIFIED AUTH ====================

  /// Executes Dat Bike v1.15.1 Full Mode challenge-response authorization
  /// (`authorizeFullMode`, Module 1136) over `c01675ec`, signing the 89-byte
  /// transcript with Android Keystore P-256 (`rawSignature64`) and logging
  /// exact hex frames + any bike error (`CertificateBadSignature`,
  /// `StaleChallenge`, `NotAllowed`, `WrongAppId`, etc.).
  Future<CertifiedBleStatus> runFullModeCertifiedAuth({
    required Uint8List phoneCertificateBytes,
    String? keyAlias,
    String? ownerPassword,
    Uint8List? bikeNonce,
    Uint8List? phoneNonce,
  }) async {
    const step = 'ble_full_certified_auth';
    final sw = Stopwatch()..start();
    final alias = _resolveAlias(keyAlias);
    final protocol = selectAccessProtocol(_lastFirmwareVersion);

    if (!transport.hasCharacteristic(CertifiedGatt.certifiedAuthorizationChar)) {
      sw.stop();
      const err = CertifiedBleError(
        code: 'MISSING_CHARACTERISTIC',
        message:
            'CERTIFIED_AUTHORIZATION_CHARACTERISTIC_UUID (c01675ec) is missing. Bike firmware may be < 1.15.1.',
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(protocol: protocol, error: err);
    }

    // Step 1: Parse and validate local PhoneCertificate structure.
    final parsedCert = parsePhoneCertificate(phoneCertificateBytes);
    if (parsedCert == null) {
      sw.stop();
      final err = CertifiedBleError(
        code: BleAccessResult.certificateMalformed.wireName,
        message:
            'Provided phoneCertificateBytes (${phoneCertificateBytes.length}B) failed parsePhoneCertificate validation (expected 139B permanent or 155B until_reset).',
        accessResult: BleAccessResult.certificateMalformed,
        rawResultCode: BleAccessResult.certificateMalformed.code,
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(
        protocol: protocol,
        error: err,
        lastResult: BleAccessResult.certificateMalformed,
      );
    }

    logger.info(
      CertifiedLogCategory.protocol,
      step,
      'Parsed PhoneCertificate (${parsedCert.kind.apiName}, ${parsedCert.rawBytes.length}B, signerKeyId=${parsedCert.signerKeyId}, mac=${parsedCert.boardMacHex}).',
      data: parsedCert.toJson(),
    );

    // Step 2: Read authorization challenge from c01675ec (up to maxReadAttempts).
    AuthorizationReadFrame? challenge;
    for (var attempt = 1; attempt <= maxReadAttempts; attempt++) {
      final raw = await transport
          .readCharacteristic(CertifiedGatt.certifiedAuthorizationChar);
      final frame = parseAuthorizationRead(raw);
      logger.info(
        CertifiedLogCategory.ble,
        step,
        'Read c01675ec attempt $attempt/$maxReadAttempts (${raw.length}B) -> '
        '${frame == null ? 'MALFORMED' : 'state=${frame.state.name}, result=${frame.result.wireName}'}.',
        data: <String, dynamic>{
          'attempt': attempt,
          'uuid': CertifiedGatt.certifiedAuthorizationChar,
          'rawHex': CertifiedAuthLogger.formatHex(raw),
          if (frame != null) 'parsed': frame.toJson(),
        },
      );

      if (frame == null) {
        sw.stop();
        final err = CertifiedBleError(
          code: 'MALFORMED_AUTH_READ',
          message: 'Failed to parse AuthorizationReadFrame (${raw.length}B).',
          details: <String, dynamic>{'rawHex': CertifiedAuthLogger.formatHex(raw)},
        );
        logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
        return _statusFromError(protocol: protocol, error: err);
      }

      _lastAuthorizationChallenge = frame;

      if (frame.state == AuthorizationReadState.authorized) {
        sw.stop();
        const summary =
            'Vehicle reported AuthorizationReadState.authorized (session already active / sessionLost without fresh challenge).';
        logger.warn(
          CertifiedLogCategory.ble,
          step,
          summary,
          durationMs: sw.elapsedMilliseconds,
          data: frame.toJson(),
        );
        return CertifiedBleStatus(
          firmwareVersion: _lastFirmwareVersion,
          protocol: protocol,
          mode: CertifiedAuthMode.full,
          lastResult: frame.result,
          sessionTag: frame.sessionTag,
          summary: summary,
          hasOwnerCharacteristic:
              transport.hasCharacteristic(CertifiedGatt.ownerChar),
          hasCertifiedAuthCharacteristic: true,
          discoveredCharacteristics: transport.listCharacteristics(),
        );
      }

      if (frame.state == AuthorizationReadState.authorization ||
          frame.state == AuthorizationReadState.pairing) {
        challenge = frame;
        break;
      }

      // state == locked -> retry or fail
      if (attempt < maxReadAttempts && lockedRetryDelay > Duration.zero) {
        await Future<void>.delayed(lockedRetryDelay);
      }
    }

    if (challenge == null ||
        challenge.boardMac == null ||
        challenge.challengeNonce == null ||
        challenge.signerKeyId == null ||
        challenge.signerKeyId == 0) {
      sw.stop();
      final result = challenge?.result ?? BleAccessResult.notAllowed;
      final err = CertifiedBleError(
        code: result.wireName,
        message:
            'Vehicle did not provide a valid authorization challenge (state=${challenge?.state.name}, signerKeyId=${challenge?.signerKeyId}, result=${result.wireName}). Complete Limited Mode owner auth first.',
        accessResult: result,
        rawResultCode: challenge?.rawResultCode ?? result.code,
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(
        protocol: protocol,
        error: err,
        lastResult: result,
      );
    }

    // Step 3: Diagnostic pre-checks (cert fit & local P-256 public key match).
    final fits = parsedCert.fits(
      boardMacHex: challenge.boardMacHex!,
      signerKeyId: challenge.signerKeyId!,
      bootNumberHex: challenge.bootNumberHex,
    );
    if (!fits) {
      logger.warn(
        CertifiedLogCategory.protocol,
        step,
        'Certificate pre-check mismatch against vehicle challenge (proceeding to send for real vehicle diagnostic response).',
        data: <String, dynamic>{
          'certMac': parsedCert.boardMacHex,
          'bikeMac': challenge.boardMacHex,
          'certSignerKeyId': parsedCert.signerKeyId,
          'bikeSignerKeyId': challenge.signerKeyId,
          'certBootNumber': parsedCert.bootNumberHex,
          'bikeBootNumber': challenge.bootNumberHex,
        },
      );
    }

    try {
      final keyInfo = await hardwareKeyService.getKeyInfo(alias: alias);
      final localPub = keyInfo.publicKeyUncompressedBytes;
      if (localPub != null && !parsedCert.matchesPhoneKey(localPub)) {
        logger.warn(
          CertifiedLogCategory.keystore,
          step,
          'Local Keystore P-256 key "$alias" does not match phoneKey embedded in PhoneCertificate.',
          data: <String, dynamic>{
            'alias': alias,
            'localPubHex': bytesToHex(localPub),
            'certPhoneKeyHex': parsedCert.phoneKeyHex,
          },
        );
      }
    } catch (e) {
      logger.warn(
        CertifiedLogCategory.keystore,
        step,
        'Could not inspect local Keystore key "$alias" before signing: $e',
      );
    }

    // Step 4: Resolve Limited Mode nonces & build 89B authorization transcript.
    final effectiveBikeNonce = bikeNonce ?? _lastBikeNonce ?? Uint8List(16);
    final effectivePhoneNonce = phoneNonce ?? _lastPhoneNonce ?? Uint8List(16);
    final usingPlaceholderNonces =
        (bikeNonce == null && _lastBikeNonce == null) ||
            (phoneNonce == null && _lastPhoneNonce == null);
    if (usingPlaceholderNonces) {
      logger.warn(
        CertifiedLogCategory.protocol,
        step,
        'Limited Mode bikeNonce/phoneNonce were not established in this session; using zero placeholder nonces for diagnostic transcript.',
      );
    }

    final transcript89 = buildAuthorizationSignedMessage(
      boardMac6: challenge.boardMac!,
      bikeNonce16: effectiveBikeNonce,
      phoneNonce16: effectivePhoneNonce,
      challengeNonce16: challenge.challengeNonce!,
      certificateBytes: phoneCertificateBytes,
    );

    logger.info(
      CertifiedLogCategory.keystore,
      step,
      'Signing 89B authorization transcript with Android Keystore P-256 key "$alias".',
      data: <String, dynamic>{
        'alias': alias,
        'transcript89Hex': CertifiedAuthLogger.formatHex(transcript89),
      },
    );

    HardwareSignature sig;
    try {
      sig = await hardwareKeyService.signPayload(
        payload: transcript89,
        alias: alias,
      );
    } catch (e, st) {
      sw.stop();
      final err = CertifiedBleError(
        code: 'KEYSTORE_SIGN_FAILED',
        message: 'Hardware P-256 signing of 89B transcript failed: $e',
      );
      logger.error(
        step,
        err.message,
        durationMs: sw.elapsedMilliseconds,
        err: e,
        stackTrace: st,
      );
      return _statusFromError(protocol: protocol, error: err);
    }

    final rawSig64 = sig.raw64Bytes;
    logger.info(
      CertifiedLogCategory.keystore,
      step,
      'Signed 89B transcript -> raw64B signature (${rawSig64.length}B, DER=${sig.derBytes.length}B).',
      data: <String, dynamic>{
        'rawSignature64Hex': sig.rawSignature64Hex,
        'derLength': sig.derBytes.length,
      },
    );

    // Step 5: Build authorization write packet (204B or 220B) & chunk-write c01675ec.
    final authWritePacket = buildAuthorizationRequest(
      certificateBytes: phoneCertificateBytes,
      rawSignature64: rawSig64,
    );
    final chunks = splitForMtu(authWritePacket, mtu: transport.mtu);

    logger.info(
      CertifiedLogCategory.ble,
      step,
      'Writing ${authWritePacket.length}B authorization request (flags0=0x${authWritePacket[0].toRadixString(16).padLeft(2, '0')}) to c01675ec in ${chunks.length} chunk(s).',
      data: <String, dynamic>{
        'uuid': CertifiedGatt.certifiedAuthorizationChar,
        'totalBytes': authWritePacket.length,
        'chunkCount': chunks.length,
        'mtu': transport.mtu,
        'packetHex': CertifiedAuthLogger.formatHex(authWritePacket, maxBytes: 256),
      },
    );

    for (var i = 0; i < chunks.length; i++) {
      await transport.writeCharacteristic(
        CertifiedGatt.certifiedAuthorizationChar,
        chunks[i],
      );
      logger.debug(
        CertifiedLogCategory.ble,
        '${step}_write_chunk',
        'Wrote chunk ${i + 1}/${chunks.length} (${chunks[i].length}B) to c01675ec.',
        data: <String, dynamic>{
          'chunkIndex': i,
          'hex': CertifiedAuthLogger.formatHex(chunks[i]),
        },
      );
    }

    // Step 6: Derive expected sessionKey & sessionTag (if owner password known).
    final pwdBytes = ownerPassword != null && ownerPassword.isNotEmpty
        ? Uint8List.fromList(utf8.encode(ownerPassword))
        : _lastOwnerPasswordBytes;
    final derivedSession = pwdBytes == null
        ? null
        : deriveCertifiedSession(
            passwordBytes: pwdBytes,
            authTranscript89: transcript89,
          );

    // Step 7: Read bike's authorization answer from c01675ec.
    final answerRaw = await transport
        .readCharacteristic(CertifiedGatt.certifiedAuthorizationChar);
    final answer = parseAuthorizationRead(answerRaw);
    sw.stop();

    logger.info(
      CertifiedLogCategory.ble,
      step,
      'Read c01675ec response (${answerRaw.length}B) -> '
      '${answer == null ? 'MALFORMED' : 'state=${answer.state.name}, result=${answer.result.wireName}'}.',
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'rawHex': CertifiedAuthLogger.formatHex(answerRaw),
        if (answer != null) 'parsed': answer.toJson(),
      },
    );

    if (answer == null) {
      final err = CertifiedBleError(
        code: 'MALFORMED_AUTH_REPLY',
        message: 'Failed to parse AuthorizationReadFrame reply (${answerRaw.length}B).',
        details: <String, dynamic>{
          'rawHex': CertifiedAuthLogger.formatHex(answerRaw),
        },
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      return _statusFromError(protocol: protocol, error: err);
    }

    if (answer.state == AuthorizationReadState.authorized &&
        answer.sessionTag != null) {
      if (derivedSession != null &&
          !constantTimeEquals(answer.sessionTag!, derivedSession.sessionTag)) {
        final err = CertifiedBleError(
          code: 'SESSION_TAG_MISMATCH',
          message:
              'Vehicle reported authorized, but sessionTag did not match HKDF-derived sessionTag.',
          accessResult: answer.result,
          rawResultCode: answer.rawResultCode,
          details: <String, dynamic>{
            'receivedSessionTagHex': bytesToHex(answer.sessionTag!),
            'expectedSessionTagHex': bytesToHex(derivedSession.sessionTag),
          },
        );
        logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
        return _statusFromError(
          protocol: protocol,
          error: err,
          lastResult: answer.result,
        );
      }

      final summary = derivedSession != null
          ? 'Full Mode certified authorization succeeded (sessionKey derived & sessionTag verified).'
          : 'Full Mode certified authorization succeeded (vehicle reported authorized).';
      logger.info(
        CertifiedLogCategory.protocol,
        step,
        summary,
        durationMs: sw.elapsedMilliseconds,
        data: <String, dynamic>{
          'boardMacHex': challenge.boardMacHex,
          'signerKeyId': challenge.signerKeyId,
          'sessionTagHex': bytesToHex(answer.sessionTag!),
          'sessionTagVerified': derivedSession != null,
        },
      );

      return CertifiedBleStatus(
        firmwareVersion: _lastFirmwareVersion,
        protocol: protocol,
        mode: CertifiedAuthMode.full,
        boardMacHex: challenge.boardMacHex,
        signerKeyId: challenge.signerKeyId,
        bootNumberHex: challenge.bootNumberHex,
        challengeNonceHex: challenge.challengeNonceHex,
        lastResult: answer.result,
        sessionKey: derivedSession?.sessionKey,
        sessionTag: answer.sessionTag,
        summary: summary,
        hasOwnerCharacteristic:
            transport.hasCharacteristic(CertifiedGatt.ownerChar),
        hasCertifiedAuthCharacteristic: true,
        discoveredCharacteristics: transport.listCharacteristics(),
      );
    }

    final err = CertifiedBleError(
      code: answer.result.wireName,
      message:
          'Full Mode authorization rejected by vehicle: ${answer.result.wireName} (${answer.rawResultCode}) — ${answer.result.description}.',
      accessResult: answer.result,
      rawResultCode: answer.rawResultCode,
      details: <String, dynamic>{
        'state': answer.state.name,
        'isCertificateRefusal': answer.result.isCertificateRefusal,
        'boardMacHex': challenge.boardMacHex,
        'signerKeyId': challenge.signerKeyId,
      },
    );
    logger.error(
      step,
      err.message,
      durationMs: sw.elapsedMilliseconds,
      data: err.toJson(),
    );

    return CertifiedBleStatus(
      firmwareVersion: _lastFirmwareVersion,
      protocol: protocol,
      mode: CertifiedAuthMode.none,
      boardMacHex: challenge.boardMacHex,
      signerKeyId: challenge.signerKeyId,
      bootNumberHex: challenge.bootNumberHex,
      challengeNonceHex: challenge.challengeNonceHex,
      lastResult: answer.result,
      summary: err.message,
      hasOwnerCharacteristic:
          transport.hasCharacteristic(CertifiedGatt.ownerChar),
      hasCertifiedAuthCharacteristic: true,
      discoveredCharacteristics: transport.listCharacteristics(),
      error: err,
    );
  }

  // ==================== HELPERS ====================

  String _resolveAlias(String? alias) {
    final trimmed = alias?.trim();
    return (trimmed == null || trimmed.isEmpty) ? defaultKeyAlias : trimmed;
  }

  Uint8List _randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }

  CertifiedBleStatus _statusFromError({
    required AccessProtocol protocol,
    required CertifiedBleError error,
    BleAccessResult? lastResult,
  }) {
    return CertifiedBleStatus(
      firmwareVersion: _lastFirmwareVersion,
      protocol: protocol,
      mode: CertifiedAuthMode.none,
      lastResult: lastResult ?? error.accessResult,
      summary: error.message,
      hasOwnerCharacteristic:
          transport.hasCharacteristic(CertifiedGatt.ownerChar),
      hasCertifiedAuthCharacteristic: transport
          .hasCharacteristic(CertifiedGatt.certifiedAuthorizationChar),
      hasLegacyAuthCharacteristic:
          transport.hasCharacteristic(CertifiedGatt.legacyAppAuthChar),
      hasFastOtaService: transport.hasService(CertifiedGatt.fastOtaService),
      discoveredCharacteristics: transport.listCharacteristics(),
      error: error,
    );
  }
}
