// Isolated Dat Bike v1.15.1 VMS Attestation, Firmware, and Phone Certificate
// HTTP client with rich step-by-step diagnostic logging.
//
// Strictly genuine protocol implementation:
// - NO Play Integrity spoofing, NO auth bypass, NO hardcoded secrets/tokens.
// - Completely independent from OtaService and BleController.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'certified_auth_logger.dart';
import 'certified_auth_models.dart';
import 'hardware_key_channel.dart';

/// Default Dat Bike VMS API base URL (`/api/v1`).
const String kDefaultVmsApiBaseUrl = 'https://vms.dat.bike/api/v1';

/// Typed exception thrown when a VMS transport or protocol precondition fails.
class VmsAttestException implements Exception {
  const VmsAttestException({
    required this.code,
    required this.message,
    this.httpStatus,
    this.details,
  });

  final String code;
  final String message;
  final int? httpStatus;
  final Map<String, dynamic>? details;

  @override
  String toString() =>
      'VmsAttestException($code${httpStatus != null ? ', http=$httpStatus' : ''}): $message';
}

/// Transparent, injectable HTTP + Keystore client for Dat Bike v1.15.1 VMS
/// attestation endpoints (`vms.dat.bike`).
class VmsAttestClient {
  VmsAttestClient({
    http.Client? httpClient,
    required this.hardwareKeyService,
    required this.logger,
    String baseUrl = kDefaultVmsApiBaseUrl,
    this.defaultKeyAlias = kDefaultCertifiedKeyAlias,
    this.timeout = const Duration(seconds: 20),
    DateTime Function()? clock,
  })  : _httpClient = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null,
        baseUrl = _stripTrailingSlash(baseUrl),
        _clock = clock ?? DateTime.now;

  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final HardwareKeyService hardwareKeyService;
  final CertifiedAuthLogger logger;
  final String baseUrl;
  final String defaultKeyAlias;
  final Duration timeout;
  final DateTime Function() _clock;

  String? _sessionToken;

  /// Latest in-memory session token returned by `/attest/register` or `/attest/assertion`.
  String? get currentSessionToken => _sessionToken;

  /// Stores a manually supplied Bearer token in memory for subsequent lab calls.
  void setSessionToken(String? token) {
    final trimmed = token?.trim();
    _sessionToken = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  /// Clears the in-memory session token.
  void clearSessionToken() {
    _sessionToken = null;
  }

  /// Closes the underlying [http.Client] if owned by this instance.
  void close() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }

  // ==================== 1. GET /attest/nonce ====================

  /// Fetches a fresh 32-byte server attestation nonce from `GET /api/v1/attest/nonce`.
  Future<AttestNonceResponse> fetchNonce() async {
    const step = 'vms_attest_nonce';
    final uri = Uri.parse('$baseUrl/attest/nonce');
    final sw = Stopwatch()..start();

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'GET $uri',
      data: <String, dynamic>{'method': 'GET', 'url': uri.toString()},
    );

    final response = await _sendGet(uri, const <String, String>{
      'Accept': 'application/json',
    }, step: step);
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final serverError = parsedJson?['error']?.toString();
      final err = VmsAttestException(
        code: serverError ?? 'http_${response.statusCode}',
        message: 'Failed to fetch VMS nonce (HTTP ${response.statusCode}).',
        httpStatus: response.statusCode,
        details: parsedJson,
      );
      logger.error(
        step,
        err.message,
        category: CertifiedLogCategory.error,
        durationMs: sw.elapsedMilliseconds,
        data: <String, dynamic>{
          'httpStatus': response.statusCode,
          'serverError': ?serverError,
        },
      );
      throw err;
    }

    final nonce = parsedJson?['nonce']?.toString().trim();
    if (nonce == null || nonce.isEmpty) {
      const err = VmsAttestException(
        code: 'INVALID_NONCE_RESPONSE',
        message: 'VMS /attest/nonce response did not contain a valid "nonce" string.',
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      throw err;
    }

    Uint8List nonceBytes;
    try {
      nonceBytes = base64UrlDecodeNormalized(nonce);
    } catch (e) {
      final err = VmsAttestException(
        code: 'INVALID_NONCE_ENCODING',
        message: 'Failed to base64url-decode VMS nonce: $e',
      );
      logger.error(step, err.message, durationMs: sw.elapsedMilliseconds);
      throw err;
    }

    if (nonceBytes.length != 32) {
      logger.warn(
        CertifiedLogCategory.protocol,
        step,
        'Decoded nonce is ${nonceBytes.length}B (expected 32B).',
        data: <String, dynamic>{'nonceByteLength': nonceBytes.length},
      );
    }

    return AttestNonceResponse(
      nonce: nonce,
      nonceBytes: nonceBytes,
      httpStatus: response.statusCode,
      durationMs: sw.elapsedMilliseconds,
      rawJson: parsedJson ?? <String, dynamic>{'nonce': nonce},
    );
  }

  // ==================== 2. POST /attest/register ====================

  /// Runs the genuine Android Keystore + `POST /api/v1/attest/register` flow.
  ///
  /// Fetches a fresh nonce, ensures (or generates with attestation challenge)
  /// an EC P-256 key in Android Keystore, computes `requestHash`, sends the
  /// registration request to VMS, and logs full server response & explanation.
  Future<AttestRegisterResult> registerDevice({
    String? integrityToken,
    String? googleIdToken,
    String? keyAlias,
    bool forceRegenerateKey = false,
  }) async {
    const step = 'vms_attest_register';
    final alias = _resolveAlias(keyAlias);
    final sw = Stopwatch()..start();

    final nonceRes = await fetchNonce();

    // Ensure hardware P-256 key exists (generate with nonce challenge when needed).
    HardwareKeyInfo keyInfo;
    if (forceRegenerateKey) {
      keyInfo = await _generateKeyLogged(
        alias: alias,
        challenge: nonceRes.nonceBytes,
        step: step,
      );
    } else {
      final existing = await hardwareKeyService.getKeyInfo(alias: alias);
      if (existing.exists &&
          existing.publicKeySpkiBase64 != null &&
          existing.publicKeySpkiBase64!.isNotEmpty) {
        keyInfo = existing;
        logger.info(
          CertifiedLogCategory.keystore,
          step,
          'Using existing Android Keystore P-256 key "$alias" (${existing.securityLevel}).',
          data: <String, dynamic>{
            'alias': alias,
            'securityLevel': existing.securityLevel,
            'certChainLength': existing.certChainBase64.length,
            'reusedExistingKey': true,
          },
        );
      } else {
        keyInfo = await _generateKeyLogged(
          alias: alias,
          challenge: nonceRes.nonceBytes,
          step: step,
        );
      }
    }

    final publicKeySpki = keyInfo.publicKeySpkiBase64;
    if (publicKeySpki == null || publicKeySpki.isEmpty) {
      sw.stop();
      const explanation =
          'Android Keystore key did not return a base64 SPKI DER public key.';
      logger.error(step, explanation, durationMs: sw.elapsedMilliseconds);
      return AttestRegisterResult(
        ok: false,
        httpStatus: 0,
        keyAlias: alias,
        errorCode: 'MISSING_PUBLIC_KEY',
        explanation: explanation,
        securityLevel: keyInfo.securityLevel,
        certChainLength: keyInfo.certChainBase64.length,
        durationMs: sw.elapsedMilliseconds,
      );
    }

    final requestHash = computePlayIntegrityRequestHash(
      nonce: nonceRes.nonce,
      publicKeySpkiBase64: publicKeySpki,
    );
    final trimmedIntegrity = integrityToken?.trim() ?? '';
    final trimmedIdToken = _normalizeOptionalString(googleIdToken);

    if (trimmedIntegrity.isEmpty) {
      logger.warn(
        CertifiedLogCategory.protocol,
        step,
        'No Play Integrity token provided; sending genuine registration request to observe server response.',
        data: <String, dynamic>{
          'expectedRequestHash': requestHash,
          'note':
              'Dat Bike VMS verifies Play Integrity verdict + com.dat.bike package identity.',
        },
      );
    }

    final uri = Uri.parse('$baseUrl/attest/register');
    final requestHeaders = const <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    final requestBody = <String, dynamic>{
      'platform': 'android',
      'keyId': alias,
      'publicKey': publicKeySpki,
      'integrityToken': trimmedIntegrity,
      'nonce': nonceRes.nonce,
      'idToken': trimmedIdToken,
    };

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'POST $uri (keyId=$alias, integrityTokenLen=${trimmedIntegrity.length})',
      data: <String, dynamic>{
        'method': 'POST',
        'url': uri.toString(),
        'headers': requestHeaders,
        'requestHash': requestHash,
        'body': <String, dynamic>{
          'platform': 'android',
          'keyId': alias,
          'publicKeyLength': publicKeySpki.length,
          'integrityToken': trimmedIntegrity.isEmpty ? '' : trimmedIntegrity,
          'nonce': nonceRes.nonce,
          'idToken': trimmedIdToken,
        },
      },
    );

    final response = await _sendPostJson(
      uri,
      headers: requestHeaders,
      body: requestBody,
      step: step,
    );
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final token = parsedJson?['sessionToken']?.toString().trim();
      if (token != null && token.isNotEmpty) {
        _sessionToken = token;
        const explanation =
            'VMS accepted device registration and issued a Bearer sessionToken.';
        logger.info(
          CertifiedLogCategory.vms,
          step,
          explanation,
          durationMs: sw.elapsedMilliseconds,
          data: <String, dynamic>{
            'httpStatus': response.statusCode,
            'sessionToken': token,
          },
        );
        return AttestRegisterResult(
          ok: true,
          httpStatus: response.statusCode,
          keyAlias: alias,
          sessionToken: token,
          explanation: explanation,
          publicKeySpkiBase64: publicKeySpki,
          requestHash: requestHash,
          securityLevel: keyInfo.securityLevel,
          certChainLength: keyInfo.certChainBase64.length,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }
    }

    final serverError = parsedJson?['error']?.toString();
    final isIntegrityFail = response.statusCode == 403 &&
        serverError == 'device_integrity_failed';
    final errorCode = isIntegrityFail
        ? 'DEVICE_INTEGRITY_FAILED'
        : (serverError ?? 'http_${response.statusCode}');

    final explanation = _explainRegisterFailure(
      statusCode: response.statusCode,
      serverError: serverError,
      hadIntegrityToken: trimmedIntegrity.isNotEmpty,
    );

    logger.warn(
      CertifiedLogCategory.vms,
      step,
      explanation,
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'httpStatus': response.statusCode,
        'errorCode': errorCode,
        'serverError': ?serverError,
      },
    );

    return AttestRegisterResult(
      ok: false,
      httpStatus: response.statusCode,
      keyAlias: alias,
      errorCode: errorCode,
      serverError: serverError,
      explanation: explanation,
      publicKeySpkiBase64: publicKeySpki,
      requestHash: requestHash,
      securityLevel: keyInfo.securityLevel,
      certChainLength: keyInfo.certChainBase64.length,
      durationMs: sw.elapsedMilliseconds,
      rawJson: parsedJson,
    );
  }

  // ==================== 3. POST /attest/assertion ====================

  /// Refreshes a VMS session by fetching a nonce, signing Android `clientData`
  /// with the hardware P-256 key, and calling `POST /api/v1/attest/assertion`.
  Future<AttestAssertionResult> refreshAssertion({String? keyAlias}) async {
    const step = 'vms_attest_assertion';
    final alias = _resolveAlias(keyAlias);
    final sw = Stopwatch()..start();

    final nonceRes = await fetchNonce();

    final epochMs = _clock().millisecondsSinceEpoch;
    final clientDataJson = jsonEncode(<String, dynamic>{
      'nonce': nonceRes.nonce,
      'ts': epochMs,
    });
    final clientDataBytes = Uint8List.fromList(utf8.encode(clientDataJson));
    final clientDataBase64 = base64Encode(clientDataBytes);

    logger.info(
      CertifiedLogCategory.keystore,
      step,
      'Signing assertion clientData (${clientDataBytes.length}B) with key "$alias".',
      data: <String, dynamic>{
        'alias': alias,
        'clientDataJson': clientDataJson,
        'clientDataBase64': clientDataBase64,
      },
    );

    final sig = await hardwareKeyService.signPayload(
      payload: clientDataBytes,
      alias: alias,
    );

    final uri = Uri.parse('$baseUrl/attest/assertion');
    final requestHeaders = const <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    final requestBody = <String, dynamic>{
      'platform': 'android',
      'keyId': alias,
      'clientData': clientDataBase64,
      'assertion': sig.derSignatureBase64,
      'nonce': nonceRes.nonce,
    };

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'POST $uri (keyId=$alias)',
      data: <String, dynamic>{
        'method': 'POST',
        'url': uri.toString(),
        'headers': requestHeaders,
        'assertionDerBytes': sig.derBytes.length,
        'rawSig64Hex': sig.rawSignature64Hex,
        'body': requestBody,
      },
    );

    final response = await _sendPostJson(
      uri,
      headers: requestHeaders,
      body: requestBody,
      step: step,
    );
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final token = parsedJson?['sessionToken']?.toString().trim();
      if (token != null && token.isNotEmpty) {
        _sessionToken = token;
        const explanation =
            'VMS verified P-256 hardware assertion and issued a fresh Bearer sessionToken.';
        logger.info(
          CertifiedLogCategory.vms,
          step,
          explanation,
          durationMs: sw.elapsedMilliseconds,
          data: <String, dynamic>{
            'httpStatus': response.statusCode,
            'sessionToken': token,
          },
        );
        return AttestAssertionResult(
          ok: true,
          httpStatus: response.statusCode,
          keyAlias: alias,
          sessionToken: token,
          explanation: explanation,
          clientDataBase64: clientDataBase64,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }
    }

    final serverError = parsedJson?['error']?.toString();
    final isIntegrityFail = response.statusCode == 403 &&
        serverError == 'device_integrity_failed';
    final errorCode = isIntegrityFail
        ? 'DEVICE_INTEGRITY_FAILED'
        : (serverError ?? 'http_${response.statusCode}');

    final String explanation;
    if (response.statusCode == 404) {
      explanation =
          'VMS returned HTTP 404: keyId "$alias" is not registered on VMS yet (registerDevice must succeed first).';
    } else if (response.statusCode == 401) {
      explanation =
          'VMS returned HTTP 401 (${serverError ?? 'unauthorized'}): assertion signature, nonce, or key binding was rejected.';
    } else if (isIntegrityFail) {
      explanation =
          'VMS returned HTTP 403 (device_integrity_failed): device attestation status is not approved by VMS.';
    } else {
      explanation =
          'VMS /attest/assertion returned HTTP ${response.statusCode}${serverError != null ? ' ($serverError)' : ''}.';
    }

    logger.warn(
      CertifiedLogCategory.vms,
      step,
      explanation,
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'httpStatus': response.statusCode,
        'errorCode': errorCode,
      },
    );

    return AttestAssertionResult(
      ok: false,
      httpStatus: response.statusCode,
      keyAlias: alias,
      errorCode: errorCode,
      serverError: serverError,
      explanation: explanation,
      clientDataBase64: clientDataBase64,
      durationMs: sw.elapsedMilliseconds,
      rawJson: parsedJson,
    );
  }

  // ==================== 4. POST /attest/internal-access ====================

  /// Checks whether a Google ID token grants internal/custom-firmware access.
  Future<InternalAccessResult> checkInternalAccess({
    required String googleIdToken,
    String? bearerTokenOverride,
  }) async {
    const step = 'vms_internal_access';
    final sw = Stopwatch()..start();
    final uri = Uri.parse('$baseUrl/attest/internal-access');
    final bearer = _resolveBearerToken(bearerTokenOverride);

    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (bearer != null) 'Authorization': 'Bearer $bearer',
    };
    final body = <String, dynamic>{'idToken': googleIdToken.trim()};

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'POST $uri',
      data: <String, dynamic>{
        'method': 'POST',
        'url': uri.toString(),
        'headers': headers,
      },
    );

    final response = await _sendPostJson(
      uri,
      headers: headers,
      body: body,
      step: step,
    );
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    final ok = response.statusCode >= 200 && response.statusCode < 300;
    return InternalAccessResult(
      ok: ok,
      httpStatus: response.statusCode,
      allowed: parsedJson?['allowed'] == true,
      customFirmware: parsedJson?['customFirmware'] == true,
      errorCode: ok
          ? null
          : (parsedJson?['error']?.toString() ?? 'http_${response.statusCode}'),
      durationMs: sw.elapsedMilliseconds,
      rawJson: parsedJson,
    );
  }

  // ==================== 5. GET /firmware ====================

  /// Queries `GET /api/v1/firmware?beta=<bool>&dev=<bool>` with `Cache-Control: no-cache`,
  /// `Authorization: Bearer ...`, and `X-Google-ID-Token` (ONLY when `dev == true`).
  Future<VmsFirmwareListResult> fetchFirmwareList({
    required bool beta,
    required bool dev,
    String? bearerTokenOverride,
    String? googleIdTokenOverride,
  }) async {
    const step = 'vms_firmware_list';
    final sw = Stopwatch()..start();

    final uri = Uri.parse('$baseUrl/firmware').replace(
      queryParameters: <String, String>{
        'beta': beta ? 'true' : 'false',
        'dev': dev ? 'true' : 'false',
      },
    );
    final bearer = _resolveBearerToken(bearerTokenOverride);
    final googleToken = _normalizeOptionalString(googleIdTokenOverride);

    final headers = <String, String>{
      'Cache-Control': 'no-cache',
      'Accept': 'application/json',
      if (bearer != null) 'Authorization': 'Bearer $bearer',
      if (dev && googleToken != null) 'X-Google-ID-Token': googleToken,
    };

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'GET $uri (beta=$beta, dev=$dev, hasBearer=${bearer != null}, hasGoogleIdToken=${dev && googleToken != null})',
      data: <String, dynamic>{
        'method': 'GET',
        'url': uri.toString(),
        'headers': headers,
      },
    );

    final response = await _sendGet(uri, headers, step: step);
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    final result = readFirmwareListAnswer(
      statusCode: response.statusCode,
      json: parsedJson,
      durationMs: sw.elapsedMilliseconds,
    );

    if (result.kind == FirmwareListAnswerKind.failed) {
      logger.warn(
        CertifiedLogCategory.vms,
        step,
        result.explanation,
        durationMs: sw.elapsedMilliseconds,
        data: result.toJson(),
      );
    } else {
      logger.info(
        CertifiedLogCategory.vms,
        step,
        result.explanation,
        durationMs: sw.elapsedMilliseconds,
        data: result.toJson(),
      );
    }

    return result;
  }

  // ==================== 6. POST /attest/authorization-certificate ====================

  /// Requests a VMS-signed phone certificate from
  /// `POST /api/v1/attest/authorization-certificate` (Module 1137).
  Future<PhoneCertificateRequestResult> requestPhoneCertificate({
    required String boardMac,
    int protocol = 1,
    int signerKeyId = 1,
    String? bootNumberHex,
    String? bearerTokenOverride,
    String? googleIdTokenOverride,
    String? keyAlias,
  }) async {
    const step = 'vms_phone_certificate';
    final alias = _resolveAlias(keyAlias);
    final sw = Stopwatch()..start();

    final normalizedMac = _normalizeHexField(boardMac, expectedBytes: 6, name: 'boardMac');
    final normalizedBoot = _normalizeHexField(
      bootNumberHex == null || bootNumberHex.trim().isEmpty
          ? '00000000000000000000000000000000'
          : bootNumberHex,
      expectedBytes: 16,
      name: 'bootNumber',
    );

    final macBytes = hexToBytes(normalizedMac);
    final bootBytes = hexToBytes(normalizedBoot);

    final nonceRes = await fetchNonce();
    if (nonceRes.nonceBytes.length != 32) {
      sw.stop();
      final msg =
          'Cannot build 59B certificate request: VMS nonce decoded to ${nonceRes.nonceBytes.length}B instead of 32B.';
      logger.error(step, msg, durationMs: sw.elapsedMilliseconds);
      return PhoneCertificateRequestResult(
        ok: false,
        httpStatus: 0,
        errorCode: 'INVALID_NONCE_LENGTH',
        explanation: msg,
        durationMs: sw.elapsedMilliseconds,
      );
    }

    final signedMsg59 = buildCertificateRequestMessage(
      protocol: protocol,
      signerKeyId: signerKeyId,
      boardMac6: macBytes,
      nonce32: nonceRes.nonceBytes,
      bootNumber16: bootBytes,
    );

    logger.info(
      CertifiedLogCategory.keystore,
      step,
      'Signing 59B certificate request message with key "$alias".',
      data: <String, dynamic>{
        'alias': alias,
        'boardMac': normalizedMac,
        'protocol': protocol,
        'signerKeyId': signerKeyId,
        'bootNumber': normalizedBoot,
        'message59Hex': CertifiedAuthLogger.formatHex(signedMsg59),
      },
    );

    final sig = await hardwareKeyService.signPayload(
      payload: signedMsg59,
      alias: alias,
    );

    final bearer = _resolveBearerToken(bearerTokenOverride);
    final googleToken = _normalizeOptionalString(googleIdTokenOverride);
    final uri = Uri.parse('$baseUrl/attest/authorization-certificate');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (bearer != null) 'Authorization': 'Bearer $bearer',
    };
    final body = <String, dynamic>{
      'mac': normalizedMac,
      'protocol': protocol,
      'signerKeyId': signerKeyId,
      'nonce': nonceRes.nonce,
      'bootNumber': normalizedBoot,
      'proof': sig.derSignatureBase64,
      'idToken': googleToken,
    };

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'POST $uri (mac=$normalizedMac, signerKeyId=$signerKeyId, hasBearer=${bearer != null})',
      data: <String, dynamic>{
        'method': 'POST',
        'url': uri.toString(),
        'headers': headers,
        'body': body,
      },
    );

    final response = await _sendPostJson(
      uri,
      headers: headers,
      body: body,
      step: step,
    );
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final certB64 = parsedJson?['certificate']?.toString().trim();
      final kind = parsedJson?['kind']?.toString().trim();
      if (certB64 == null || certB64.isEmpty) {
        const msg = 'VMS returned HTTP 200 but omitted "certificate" field.';
        logger.error(step, msg, durationMs: sw.elapsedMilliseconds);
        return PhoneCertificateRequestResult(
          ok: false,
          httpStatus: response.statusCode,
          errorCode: 'MISSING_CERTIFICATE',
          explanation: msg,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }

      final parsedCert = parsePhoneCertificateBase64(certB64);
      if (parsedCert == null) {
        const msg =
            'Failed to parse returned base64 phone certificate (expected 139B permanent or 155B until_reset).';
        logger.error(step, msg, durationMs: sw.elapsedMilliseconds);
        return PhoneCertificateRequestResult(
          ok: false,
          httpStatus: response.statusCode,
          certificateBase64: certB64,
          kind: kind,
          errorCode: 'MALFORMED_CERTIFICATE',
          explanation: msg,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }

      // Module 1137 validation: (kind === 'until_reset') === Boolean(parsed.bootNumber)
      final isUntilResetKind = kind == 'until_reset';
      final hasBootNumber = parsedCert.bootNumberBytes != null;
      if (kind != null && isUntilResetKind != hasBootNumber) {
        final msg =
            'Certificate kind mismatch: server kind="$kind" vs parsed wire kind="${parsedCert.kind.apiName}".';
        logger.error(step, msg, durationMs: sw.elapsedMilliseconds);
        return PhoneCertificateRequestResult(
          ok: false,
          httpStatus: response.statusCode,
          certificate: parsedCert,
          certificateBase64: certB64,
          kind: kind,
          errorCode: 'certificate_kind_mismatch',
          explanation: msg,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }

      final explanation =
          'Issued ${parsedCert.kind.apiName} PhoneCertificate (${parsedCert.rawBytes.length}B, signerKeyId=${parsedCert.signerKeyId}, mac=${parsedCert.boardMacHex}).';
      logger.info(
        CertifiedLogCategory.vms,
        step,
        explanation,
        durationMs: sw.elapsedMilliseconds,
        data: parsedCert.toJson(),
      );

      return PhoneCertificateRequestResult(
        ok: true,
        httpStatus: response.statusCode,
        certificate: parsedCert,
        certificateBase64: certB64,
        kind: kind ?? parsedCert.kind.apiName,
        explanation: explanation,
        durationMs: sw.elapsedMilliseconds,
        rawJson: parsedJson,
      );
    }

    final serverError = parsedJson?['error']?.toString();
    final errorCode = serverError ?? 'http_${response.statusCode}';
    final explanation =
        'VMS rejected phone certificate request (HTTP ${response.statusCode}, error=$errorCode).';
    logger.warn(
      CertifiedLogCategory.vms,
      step,
      explanation,
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'httpStatus': response.statusCode,
        'errorCode': errorCode,
      },
    );

    return PhoneCertificateRequestResult(
      ok: false,
      httpStatus: response.statusCode,
      errorCode: errorCode,
      explanation: explanation,
      durationMs: sw.elapsedMilliseconds,
      rawJson: parsedJson,
    );
  }

  // ==================== 7. POST /firmware/approval ====================

  /// Requests a 112-byte signed firmware approval from `POST /api/v1/firmware/approval`.
  Future<FirmwareApprovalResult> requestFirmwareApproval({
    required String boardMac,
    required FirmwareTarget target,
    required int fileSize,
    required String sha256Hex,
    String? bearerTokenOverride,
    String? googleIdTokenOverride,
  }) async {
    const step = 'vms_firmware_approval';
    final sw = Stopwatch()..start();

    final normalizedMac =
        _normalizeHexField(boardMac, expectedBytes: 6, name: 'boardMac');
    final normalizedSha =
        _normalizeHexField(sha256Hex, expectedBytes: 32, name: 'sha256Hex');

    final bearer = _resolveBearerToken(bearerTokenOverride);
    final googleToken = _normalizeOptionalString(googleIdTokenOverride);
    final uri = Uri.parse('$baseUrl/firmware/approval');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (bearer != null) 'Authorization': 'Bearer $bearer',
    };
    final body = <String, dynamic>{
      'mac': normalizedMac,
      'target': target.apiName,
      'size': fileSize,
      'sha256': normalizedSha,
      'idToken': ?googleToken,
    };

    logger.info(
      CertifiedLogCategory.vms,
      step,
      'POST $uri (mac=$normalizedMac, target=${target.apiName}, size=$fileSize)',
      data: <String, dynamic>{
        'method': 'POST',
        'url': uri.toString(),
        'headers': headers,
        'body': body,
      },
    );

    final response = await _sendPostJson(
      uri,
      headers: headers,
      body: body,
      step: step,
    );
    sw.stop();

    final parsedJson = _tryDecodeJsonMap(response.body);
    _logHttpResponse(step, response, parsedJson, sw.elapsedMilliseconds);

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final approvalB64 = parsedJson?['approval']?.toString().trim();
      if (approvalB64 == null || approvalB64.isEmpty) {
        const msg = 'VMS returned HTTP 200 without an "approval" base64 field.';
        logger.error(step, msg, durationMs: sw.elapsedMilliseconds);
        return FirmwareApprovalResult(
          ok: false,
          httpStatus: response.statusCode,
          errorCode: 'MISSING_APPROVAL',
          explanation: msg,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }

      final parsed = parseFirmwareApprovalBase64(approvalB64);
      if (parsed == null) {
        const msg =
            'VMS firmware approval failed 112-byte wire format validation (parseFirmwareApproval).';
        logger.error(step, msg, durationMs: sw.elapsedMilliseconds);
        return FirmwareApprovalResult(
          ok: false,
          httpStatus: response.statusCode,
          approvalBase64: approvalB64,
          errorCode: 'MALFORMED_APPROVAL',
          explanation: msg,
          durationMs: sw.elapsedMilliseconds,
          rawJson: parsedJson,
        );
      }

      final explanation =
          'Parsed 112B FirmwareApproval (target=${parsed.target.apiName}, scope=${parsed.scope.name}, signerKeyId=${parsed.signerKeyId}, size=${parsed.fileSize}).';
      logger.info(
        CertifiedLogCategory.vms,
        step,
        explanation,
        durationMs: sw.elapsedMilliseconds,
        data: parsed.toJson(),
      );

      return FirmwareApprovalResult(
        ok: true,
        httpStatus: response.statusCode,
        approval: parsed,
        approvalBase64: approvalB64,
        explanation: explanation,
        durationMs: sw.elapsedMilliseconds,
        rawJson: parsedJson,
      );
    }

    final serverError = parsedJson?['error']?.toString();
    final errorCode = serverError ?? 'http_${response.statusCode}';
    final explanation =
        'VMS rejected firmware approval request (HTTP ${response.statusCode}, error=$errorCode).';
    logger.warn(
      CertifiedLogCategory.vms,
      step,
      explanation,
      durationMs: sw.elapsedMilliseconds,
      data: <String, dynamic>{
        'httpStatus': response.statusCode,
        'errorCode': errorCode,
      },
    );

    return FirmwareApprovalResult(
      ok: false,
      httpStatus: response.statusCode,
      errorCode: errorCode,
      explanation: explanation,
      durationMs: sw.elapsedMilliseconds,
      rawJson: parsedJson,
    );
  }

  // ==================== 8. FULL DIAGNOSTIC PIPELINE ====================

  /// Runs the end-to-end VMS registration and attestation diagnostic pipeline
  /// step-by-step, capturing and logging every stage transparently.
  Future<FullRegistrationDiagnosticResult> runFullRegistrationDiagnostic({
    String? integrityToken,
    String? bearerTokenOverride,
    String? googleIdTokenOverride,
    String? boardMac,
    int signerKeyId = 1,
    String? bootNumberHex,
    bool beta = false,
    bool dev = false,
    String? keyAlias,
  }) async {
    const step = 'vms_full_diagnostic';
    final totalSw = Stopwatch()..start();
    final alias = _resolveAlias(keyAlias);
    final reports = <VmsStepReport>[];

    AttestNonceResponse? nonceRes;
    AttestRegisterResult? registerRes;
    AttestAssertionResult? assertionRes;
    VmsFirmwareListResult? fwListRes;
    PhoneCertificateRequestResult? phoneCertRes;

    logger.info(
      CertifiedLogCategory.protocol,
      step,
      'Starting full VMS v1.15.1 registration & attestation diagnostic pipeline.',
      data: <String, dynamic>{
        'baseUrl': baseUrl,
        'keyAlias': alias,
        'beta': beta,
        'dev': dev,
        'hasIntegrityToken':
            integrityToken != null && integrityToken.trim().isNotEmpty,
        'hasBearerOverride':
            bearerTokenOverride != null && bearerTokenOverride.trim().isNotEmpty,
        'hasGoogleIdToken':
            googleIdTokenOverride != null && googleIdTokenOverride.trim().isNotEmpty,
        if (boardMac != null && boardMac.trim().isNotEmpty) 'boardMac': boardMac,
      },
    );

    // Step 1: Fetch nonce
    try {
      nonceRes = await fetchNonce();
      reports.add(
        VmsStepReport(
          step: 'GET /attest/nonce',
          ok: true,
          httpStatus: nonceRes.httpStatus,
          summary: 'Received ${nonceRes.nonceBytes.length}B nonce from VMS.',
          durationMs: nonceRes.durationMs,
          details: nonceRes.toJson(),
        ),
      );
    } catch (e) {
      reports.add(
        VmsStepReport(
          step: 'GET /attest/nonce',
          ok: false,
          httpStatus: e is VmsAttestException ? e.httpStatus : null,
          summary: 'Failed to fetch nonce: $e',
          durationMs: totalSw.elapsedMilliseconds,
        ),
      );
    }

    // Step 2: Register device (Android Keystore P-256 + POST /attest/register)
    try {
      registerRes = await registerDevice(
        integrityToken: integrityToken,
        googleIdToken: googleIdTokenOverride,
        keyAlias: alias,
      );
      reports.add(
        VmsStepReport(
          step: 'POST /attest/register',
          ok: registerRes.ok,
          httpStatus: registerRes.httpStatus,
          summary: registerRes.ok
              ? 'Device registered; sessionToken acquired.'
              : 'Rejected (HTTP ${registerRes.httpStatus}, ${registerRes.errorCode ?? 'error'}).',
          explanation: registerRes.explanation,
          durationMs: registerRes.durationMs,
          details: registerRes.toJson(),
        ),
      );
    } catch (e) {
      reports.add(
        VmsStepReport(
          step: 'POST /attest/register',
          ok: false,
          summary: 'Device registration threw error: $e',
          durationMs: totalSw.elapsedMilliseconds,
        ),
      );
    }

    // Step 3: Refresh assertion (P-256 sign + POST /attest/assertion)
    try {
      assertionRes = await refreshAssertion(keyAlias: alias);
      reports.add(
        VmsStepReport(
          step: 'POST /attest/assertion',
          ok: assertionRes.ok,
          httpStatus: assertionRes.httpStatus,
          summary: assertionRes.ok
              ? 'Hardware P-256 assertion verified by VMS.'
              : 'Rejected (HTTP ${assertionRes.httpStatus}, ${assertionRes.errorCode ?? 'error'}).',
          explanation: assertionRes.explanation,
          durationMs: assertionRes.durationMs,
          details: assertionRes.toJson(),
        ),
      );
    } catch (e) {
      reports.add(
        VmsStepReport(
          step: 'POST /attest/assertion',
          ok: false,
          summary: 'Assertion refresh threw error: $e',
          durationMs: totalSw.elapsedMilliseconds,
        ),
      );
    }

    // Step 4: Firmware list check
    try {
      fwListRes = await fetchFirmwareList(
        beta: beta,
        dev: dev,
        bearerTokenOverride: bearerTokenOverride,
        googleIdTokenOverride: googleIdTokenOverride,
      );
      reports.add(
        VmsStepReport(
          step: 'GET /firmware',
          ok: fwListRes.ok,
          httpStatus: fwListRes.httpStatus,
          summary: fwListRes.kind == FirmwareListAnswerKind.release
              ? 'Release ${fwListRes.version} (${fwListRes.firmwares.length} targets).'
              : fwListRes.explanation,
          explanation: fwListRes.explanation,
          durationMs: fwListRes.durationMs,
          details: fwListRes.toJson(),
        ),
      );
    } catch (e) {
      reports.add(
        VmsStepReport(
          step: 'GET /firmware',
          ok: false,
          summary: 'Firmware list check threw error: $e',
          durationMs: totalSw.elapsedMilliseconds,
        ),
      );
    }

    // Step 5 (optional): Request phone certificate if boardMac is provided
    if (boardMac != null && boardMac.trim().isNotEmpty) {
      try {
        phoneCertRes = await requestPhoneCertificate(
          boardMac: boardMac,
          signerKeyId: signerKeyId,
          bootNumberHex: bootNumberHex,
          bearerTokenOverride: bearerTokenOverride,
          googleIdTokenOverride: googleIdTokenOverride,
          keyAlias: alias,
        );
        reports.add(
          VmsStepReport(
            step: 'POST /attest/authorization-certificate',
            ok: phoneCertRes.ok,
            httpStatus: phoneCertRes.httpStatus,
            summary: phoneCertRes.ok
                ? 'Received ${phoneCertRes.kind} phone certificate.'
                : 'Rejected (HTTP ${phoneCertRes.httpStatus}, ${phoneCertRes.errorCode ?? 'error'}).',
            explanation: phoneCertRes.explanation,
            durationMs: phoneCertRes.durationMs,
            details: phoneCertRes.toJson(),
          ),
        );
      } catch (e) {
        reports.add(
          VmsStepReport(
            step: 'POST /attest/authorization-certificate',
            ok: false,
            summary: 'Phone certificate request threw error: $e',
            durationMs: totalSw.elapsedMilliseconds,
          ),
        );
      }
    }

    totalSw.stop();
    final passed = reports.where((r) => r.ok).length;
    final overallSuccess = reports.isNotEmpty && passed == reports.length;
    final summary =
        'Completed $passed/${reports.length} VMS diagnostic steps in ${totalSw.elapsedMilliseconds}ms.';

    logger.info(
      CertifiedLogCategory.protocol,
      step,
      summary,
      durationMs: totalSw.elapsedMilliseconds,
      data: <String, dynamic>{
        'passed': passed,
        'total': reports.length,
        'overallSuccess': overallSuccess,
      },
    );

    return FullRegistrationDiagnosticResult(
      overallSuccess: overallSuccess,
      summary: summary,
      steps: List<VmsStepReport>.unmodifiable(reports),
      totalDurationMs: totalSw.elapsedMilliseconds,
      nonce: nonceRes,
      registerResult: registerRes,
      assertionResult: assertionRes,
      firmwareListResult: fwListRes,
      phoneCertificateResult: phoneCertRes,
    );
  }

  // ==================== INTERNAL HELPERS ====================

  Future<HardwareKeyInfo> _generateKeyLogged({
    required String alias,
    required Uint8List challenge,
    required String step,
  }) async {
    logger.info(
      CertifiedLogCategory.keystore,
      step,
      'Generating Android Keystore EC P-256 key "$alias" with ${challenge.length}B attestation challenge.',
      data: <String, dynamic>{
        'alias': alias,
        'challengeHex': CertifiedAuthLogger.formatHex(challenge),
      },
    );
    final info = await hardwareKeyService.generateKey(
      alias: alias,
      challenge: challenge,
    );
    logger.info(
      CertifiedLogCategory.keystore,
      step,
      'Generated P-256 key "$alias" (securityLevel=${info.securityLevel}, certChain=${info.certChainBase64.length}).',
      data: info.toJson(),
    );
    return info;
  }

  Future<http.Response> _sendGet(
    Uri uri,
    Map<String, String> headers, {
    required String step,
  }) async {
    try {
      return await _httpClient.get(uri, headers: headers).timeout(timeout);
    } on TimeoutException catch (e) {
      final err = VmsAttestException(
        code: 'TIMEOUT',
        message: 'GET $uri timed out after ${timeout.inSeconds}s.',
      );
      logger.error(step, err.message, err: e);
      throw err;
    } catch (e, st) {
      final err = VmsAttestException(
        code: 'NETWORK_ERROR',
        message: 'GET $uri network error: $e',
      );
      logger.error(step, err.message, err: e, stackTrace: st);
      throw err;
    }
  }

  Future<http.Response> _sendPostJson(
    Uri uri, {
    required Map<String, String> headers,
    required Map<String, dynamic> body,
    required String step,
  }) async {
    try {
      return await _httpClient
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);
    } on TimeoutException catch (e) {
      final err = VmsAttestException(
        code: 'TIMEOUT',
        message: 'POST $uri timed out after ${timeout.inSeconds}s.',
      );
      logger.error(step, err.message, err: e);
      throw err;
    } catch (e, st) {
      final err = VmsAttestException(
        code: 'NETWORK_ERROR',
        message: 'POST $uri network error: $e',
      );
      logger.error(step, err.message, err: e, stackTrace: st);
      throw err;
    }
  }

  void _logHttpResponse(
    String step,
    http.Response response,
    Map<String, dynamic>? parsedJson,
    int durationMs,
  ) {
    final preview = response.body.length > 1000
        ? '${response.body.substring(0, 1000)}…(len=${response.body.length})'
        : response.body;
    logger.debug(
      CertifiedLogCategory.vms,
      '${step}_response',
      'HTTP ${response.statusCode} (${response.bodyBytes.length}B)',
      durationMs: durationMs,
      data: <String, dynamic>{
        'statusCode': response.statusCode,
        'responseHeaders': response.headers,
        if (parsedJson != null) 'json': parsedJson else 'body': preview,
      },
    );
  }

  static Map<String, dynamic>? _tryDecodeJsonMap(String body) {
    if (body.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  String _resolveAlias(String? alias) {
    final trimmed = alias?.trim();
    return (trimmed == null || trimmed.isEmpty) ? defaultKeyAlias : trimmed;
  }

  String? _resolveBearerToken(String? override) {
    final trimmed = override?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    return _sessionToken;
  }

  static String? _normalizeOptionalString(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  static String _normalizeHexField(
    String raw, {
    required int expectedBytes,
    required String name,
  }) {
    final cleaned = raw
        .trim()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .replaceAll(' ', '')
        .toLowerCase();
    final expectedChars = expectedBytes * 2;
    if (cleaned.length != expectedChars ||
        !RegExp(r'^[0-9a-f]+$').hasMatch(cleaned)) {
      throw VmsAttestException(
        code: 'INVALID_ARGUMENT',
        message:
            '$name must be $expectedChars hex chars ($expectedBytes bytes), got "$raw".',
      );
    }
    return cleaned;
  }

  static String _stripTrailingSlash(String url) {
    var out = url.trim();
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  static String _explainRegisterFailure({
    required int statusCode,
    required String? serverError,
    required bool hadIntegrityToken,
  }) {
    if (statusCode == 403 && serverError == 'device_integrity_failed') {
      return 'Expected VMS rejection: HTTP 403 (device_integrity_failed). '
          'Dat Bike VMS verifies Play Integrity + official com.dat.bike package '
          'signing identity, so vn.mybike.mybike_app cannot self-register without '
          'an authorized Play Integrity verdict or a valid session token.';
    }
    if ((statusCode == 400 || statusCode == 401 || statusCode == 403) &&
        !hadIntegrityToken) {
      return 'Expected VMS rejection: HTTP $statusCode'
          '${serverError != null ? ' ($serverError)' : ''}. '
          'No Play Integrity token was supplied, and VMS requires Play Integrity '
          'attestation for official com.dat.bike builds.';
    }
    return 'VMS /attest/register rejected request with HTTP $statusCode'
        '${serverError != null ? ' ($serverError)' : ''}.';
  }
}
