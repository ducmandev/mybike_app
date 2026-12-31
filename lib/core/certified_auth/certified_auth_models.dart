// Data models, protocol selection, wire-format parsers, and cryptographic frame
// builders for the isolated Dat Bike v1.15.1 Certified Auth Lab.
//
// All structures match the Dat Bike v1.15.1 certified access specification
// without containing any hardcoded secrets, private keys, or pairing tokens.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'hardware_key_channel.dart';

/// Minimum firmware version that uses the v1.15.1 Certified Access BLE protocol.
const String certifiedAccessMinVersion = '1.15.1';

/// Alias matching the upstream constant name in Dat Bike protocol specs.
// ignore: constant_identifier_names
const String CERTIFIED_ACCESS_MIN_VERSION = certifiedAccessMinVersion;

/// Firmware version reported by local/dev firmware builds (treated as certified).
const String devBuildVersion = '0.0.0';

/// BLE access protocol version byte in v1.15.1 certified access frames.
const int kBleAccessProtocolVersion = 0x01;

/// Signed object type tags used in Dat Bike v1.15.1 protocol.
const int kSignedPhoneCertificateTag = 0x01;
const int kSignedCertificateRequestTag = 0x02;
const int kSignedAuthorizationRequestTag = 0x03;
const int kSignedFirmwareApprovalTag = 0x05;

/// Fixed wire sizes (bytes).
const int kPhoneCertificatePermanentBytes = 139;
const int kPhoneCertificateUntilResetBytes = 155;
const int kCertificateRequestMessageBytes = 59;
const int kAuthorizationSignedMessageBytes = 89;
const int kFirmwareApprovalBytes = 112;
const int kP256UncompressedPointBytes = 65;
const int kP256SpkiDerBytes = 91;
const int kP256RawSignatureBytes = 64;
const int kOwnerPasswordMaxBytes = 32;
const int kAttWriteOverheadBytes = 3;
const int kAttValueMaxBytes = 512;

/// Isolated GATT UUID constants for v1.15.1 Certified Auth diagnostics.
/// Kept completely separate from `lib/core/ble/gatt.dart`.
class CertifiedGatt {
  CertifiedGatt._();

  static const String authService = '10cb0217-ff02-4474-a1ef-6fd88b5bdaea';
  static const String ownerChar = '02bf5f92-7af3-4b3f-970c-a5fc05844999';
  static const String certifiedAuthorizationChar =
      'c01675ec-6bbb-4aac-93ab-fa1bb3f115cc';

  // Legacy / reference UUIDs (read-only inspection only).
  static const String legacyAppAuthChar =
      'c8eaf27b-9fb7-4bc3-b11a-bf68c97b1b1f';
  static const String legacyAuthorizationChar =
      '5e9a2c71-0b3d-4f86-a1c2-7d4e8f0b9a63';
  static const String legacyAuthStatusChar =
      '91e84eb0-dea0-436f-a157-f21d89443b32';

  static const String infoService = 'd4905f67-8931-4faa-8c61-86ec7490f3c5';
  static const String firmwareVersionChar =
      'd1da175e-b1b5-4248-8f36-98c9482b8d24';
  static const String fastOtaService = '5b6d1069-a0bc-4875-ba5b-fdc94647d918';
}

// ==================== PROTOCOL SELECTION ====================

/// Access protocol family selected based on bike firmware version.
enum AccessProtocol {
  legacy,
  certified,
  unknown,
}

final RegExp _semverRegex = RegExp(r'^(\d+)\.(\d+)\.(\d+)(?:-.+)?$');

/// Selects the Dat Bike BLE access protocol for a firmware version string.
///
/// Rules (Module 1135):
/// - `null`, empty, or non-semver -> [AccessProtocol.unknown]
/// - `'0.0.0'` (dev build) -> [AccessProtocol.certified]
/// - `>= '1.15.1'` -> [AccessProtocol.certified]
/// - `< '1.15.1'` -> [AccessProtocol.legacy]
AccessProtocol selectAccessProtocol(String? version) {
  if (version == null) return AccessProtocol.unknown;
  final trimmed = version.trim();
  if (trimmed.isEmpty) return AccessProtocol.unknown;

  final match = _semverRegex.firstMatch(trimmed);
  if (match == null) return AccessProtocol.unknown;

  final major = int.parse(match.group(1)!);
  final minor = int.parse(match.group(2)!);
  final patch = int.parse(match.group(3)!);

  if (major == 0 && minor == 0 && patch == 0) {
    return AccessProtocol.certified;
  }

  final minMatch = _semverRegex.firstMatch(certifiedAccessMinVersion)!;
  final minMajor = int.parse(minMatch.group(1)!);
  final minMinor = int.parse(minMatch.group(2)!);
  final minPatch = int.parse(minMatch.group(3)!);

  if (major != minMajor) {
    return major > minMajor ? AccessProtocol.certified : AccessProtocol.legacy;
  }
  if (minor != minMinor) {
    return minor > minMinor ? AccessProtocol.certified : AccessProtocol.legacy;
  }
  return patch >= minPatch ? AccessProtocol.certified : AccessProtocol.legacy;
}

// ==================== BLE RESULT CODES & MODES ====================

/// Current authorization mode achieved on the BLE certified auth session.
enum CertifiedAuthMode {
  none,
  limited,
  full,
}

/// Bike-reported `BleAccessResult` status/error codes (Module 1062).
enum BleAccessResult {
  none(0, 'None', 'No result yet'),
  accepted(1, 'Accepted', 'Accepted by vehicle'),
  staleChallenge(16, 'StaleChallenge', 'Challenge expired or rotated; re-read required'),
  malformed(17, 'Malformed', 'Request packet format or length is invalid'),
  wrongOwnerProof(18, 'WrongOwnerProof', 'Owner password HMAC proof rejected'),
  notAllowed(19, 'NotAllowed', 'Operation not allowed in current vehicle state'),
  certificateMalformed(
    32,
    'CertificateMalformed',
    'Phone certificate wire format is malformed',
  ),
  certificateUnknownSigner(
    33,
    'CertificateUnknownSigner',
    'Vehicle does not recognize the certificate signerKeyId',
  ),
  certificateOtherBoard(
    34,
    'CertificateOtherBoard',
    'Certificate board MAC does not match this vehicle',
  ),
  certificateBadSignature(
    35,
    'CertificateBadSignature',
    'Vehicle failed to verify VMS signature on phone certificate',
  ),
  badPhoneSignature(
    36,
    'BadPhoneSignature',
    'Vehicle failed to verify phone P-256 signature over auth transcript',
  ),
  badPhoneKey(
    37,
    'BadPhoneKey',
    'Phone P-256 public key in certificate is invalid',
  ),
  passwordNotSaved(
    38,
    'PasswordNotSaved',
    'Vehicle has no saved owner password configured',
  ),
  wrongAppId(
    39,
    'WrongAppId',
    'iOS App Attest app ID does not match vehicle policy',
  ),
  certificateOtherBootNumber(
    40,
    'CertificateOtherBootNumber',
    'Until-reset certificate boot number does not match vehicle boot number',
  ),
  unknown(-1, 'Unknown', 'Unrecognized BleAccessResult code');

  const BleAccessResult(this.code, this.wireName, this.description);

  final int code;
  final String wireName;
  final String description;

  /// True for certificate refusal codes (`32, 33, 34, 35, 40`).
  bool get isCertificateRefusal =>
      code == 32 || code == 33 || code == 34 || code == 35 || code == 40;

  static BleAccessResult fromCode(int code) {
    for (final value in BleAccessResult.values) {
      if (value.code == code) return value;
    }
    return BleAccessResult.unknown;
  }
}

/// Structured error returned or thrown by certified BLE diagnostic steps.
class CertifiedBleError implements Exception {
  const CertifiedBleError({
    required this.code,
    required this.message,
    this.accessResult,
    this.rawResultCode,
    this.details,
  });

  final String code;
  final String message;
  final BleAccessResult? accessResult;
  final int? rawResultCode;
  final Map<String, dynamic>? details;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'code': code,
        'message': message,
        if (accessResult != null) 'accessResult': accessResult!.wireName,
        if (rawResultCode != null) 'rawResultCode': rawResultCode,
        if (details != null) 'details': details,
      };

  @override
  String toString() => 'CertifiedBleError($code): $message';
}

/// Diagnostic snapshot returned by [CertifiedBleSession] operations.
class CertifiedBleStatus {
  const CertifiedBleStatus({
    required this.protocol,
    required this.mode,
    required this.summary,
    this.firmwareVersion,
    this.boardMacHex,
    this.signerKeyId,
    this.bootNumberHex,
    this.challengeNonceHex,
    this.lastResult,
    this.hasOwnerCharacteristic = false,
    this.hasCertifiedAuthCharacteristic = false,
    this.hasLegacyAuthCharacteristic = false,
    this.hasFastOtaService = false,
    this.discoveredCharacteristics = const <String, List<String>>{},
    this.sessionKey,
    this.sessionTag,
    this.error,
  });

  final String? firmwareVersion;
  final AccessProtocol protocol;
  final CertifiedAuthMode mode;
  final String summary;
  final String? boardMacHex;
  final int? signerKeyId;
  final String? bootNumberHex;
  final String? challengeNonceHex;
  final BleAccessResult? lastResult;
  final bool hasOwnerCharacteristic;
  final bool hasCertifiedAuthCharacteristic;
  final bool hasLegacyAuthCharacteristic;
  final bool hasFastOtaService;
  final Map<String, List<String>> discoveredCharacteristics;
  final Uint8List? sessionKey;
  final Uint8List? sessionTag;
  final CertifiedBleError? error;

  bool get ok => error == null;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'firmwareVersion': firmwareVersion,
        'protocol': protocol.name,
        'mode': mode.name,
        'summary': summary,
        if (boardMacHex != null) 'boardMacHex': boardMacHex,
        if (signerKeyId != null) 'signerKeyId': signerKeyId,
        if (bootNumberHex != null) 'bootNumberHex': bootNumberHex,
        if (challengeNonceHex != null) 'challengeNonceHex': challengeNonceHex,
        if (lastResult != null) 'lastResult': lastResult!.wireName,
        'hasOwnerCharacteristic': hasOwnerCharacteristic,
        'hasCertifiedAuthCharacteristic': hasCertifiedAuthCharacteristic,
        'hasLegacyAuthCharacteristic': hasLegacyAuthCharacteristic,
        'hasFastOtaService': hasFastOtaService,
        'discoveredCharacteristicCount': discoveredCharacteristics.length,
        if (error != null) 'error': error!.toJson(),
      };
}

// ==================== BLE WIRE FRAMES (M1062) ====================

enum OwnerReadState {
  challenge(0),
  authenticated(1),
  locked(2);

  const OwnerReadState(this.code);
  final int code;

  static OwnerReadState? fromCode(int code) {
    for (final s in OwnerReadState.values) {
      if (s.code == code) return s;
    }
    return null;
  }
}

class OwnerReadFrame {
  const OwnerReadFrame({
    required this.protocolVersion,
    required this.state,
    required this.result,
    required this.rawResultCode,
    this.bikeNonce,
    this.bikeTag,
  });

  final int protocolVersion;
  final OwnerReadState state;
  final BleAccessResult result;
  final int rawResultCode;
  final Uint8List? bikeNonce;
  final Uint8List? bikeTag;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'protocolVersion': protocolVersion,
        'state': state.name,
        'result': result.wireName,
        'rawResultCode': rawResultCode,
        if (bikeNonce != null) 'bikeNonceHex': bytesToHex(bikeNonce!),
        if (bikeTag != null) 'bikeTagHex': bytesToHex(bikeTag!),
      };
}

enum AuthorizationReadState {
  locked(0),
  authorization(1),
  pairing(2),
  authorized(3);

  const AuthorizationReadState(this.code);
  final int code;

  static AuthorizationReadState? fromCode(int code) {
    for (final s in AuthorizationReadState.values) {
      if (s.code == code) return s;
    }
    return null;
  }
}

class AuthorizationReadFrame {
  const AuthorizationReadFrame({
    required this.protocolVersion,
    required this.state,
    required this.result,
    required this.rawResultCode,
    this.signerKeyId,
    this.boardMac,
    this.challengeNonce,
    this.bikeKey,
    this.bootNumber,
    this.sessionTag,
  });

  final int protocolVersion;
  final AuthorizationReadState state;
  final BleAccessResult result;
  final int rawResultCode;
  final int? signerKeyId;
  final Uint8List? boardMac;
  final Uint8List? challengeNonce;
  final Uint8List? bikeKey;
  final Uint8List? bootNumber;
  final Uint8List? sessionTag;

  String? get boardMacHex => boardMac == null ? null : bytesToHex(boardMac!);
  String? get challengeNonceHex =>
      challengeNonce == null ? null : bytesToHex(challengeNonce!);
  String? get bootNumberHex =>
      bootNumber == null ? null : bytesToHex(bootNumber!);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'protocolVersion': protocolVersion,
        'state': state.name,
        'result': result.wireName,
        'rawResultCode': rawResultCode,
        if (signerKeyId != null) 'signerKeyId': signerKeyId,
        if (boardMac != null) 'boardMacHex': bytesToHex(boardMac!),
        if (challengeNonce != null)
          'challengeNonceHex': bytesToHex(challengeNonce!),
        if (bikeKey != null) 'bikeKeyHex': bytesToHex(bikeKey!),
        if (bootNumber != null) 'bootNumberHex': bytesToHex(bootNumber!),
        if (sessionTag != null) 'sessionTagHex': bytesToHex(sessionTag!),
      };
}

// ==================== VMS ATTESTATION & CERTIFICATE MODELS ====================

/// Step-by-step diagnostic record produced by VMS workflows.
class VmsStepReport {
  const VmsStepReport({
    required this.step,
    required this.ok,
    required this.summary,
    required this.durationMs,
    this.httpStatus,
    this.explanation,
    this.details,
  });

  final String step;
  final bool ok;
  final int? httpStatus;
  final String summary;
  final String? explanation;
  final int durationMs;
  final Map<String, dynamic>? details;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'step': step,
        'ok': ok,
        if (httpStatus != null) 'httpStatus': httpStatus,
        'summary': summary,
        if (explanation != null) 'explanation': explanation,
        'durationMs': durationMs,
        if (details != null) 'details': details,
      };
}

/// Response from `GET /api/v1/attest/nonce`.
class AttestNonceResponse {
  const AttestNonceResponse({
    required this.nonce,
    required this.nonceBytes,
    required this.httpStatus,
    required this.durationMs,
    required this.rawJson,
  });

  final String nonce;
  final Uint8List nonceBytes;
  final int httpStatus;
  final int durationMs;
  final Map<String, dynamic> rawJson;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'nonce': nonce,
        'nonceByteLength': nonceBytes.length,
        'httpStatus': httpStatus,
        'durationMs': durationMs,
      };
}

/// Result of `POST /api/v1/attest/register`.
class AttestRegisterResult {
  const AttestRegisterResult({
    required this.ok,
    required this.httpStatus,
    required this.keyAlias,
    required this.explanation,
    required this.durationMs,
    this.sessionToken,
    this.errorCode,
    this.serverError,
    this.publicKeySpkiBase64,
    this.requestHash,
    this.securityLevel,
    this.certChainLength,
    this.rawJson,
  });

  final bool ok;
  final int httpStatus;
  final String keyAlias;
  final String? sessionToken;
  final String? errorCode;
  final String? serverError;
  final String explanation;
  final String? publicKeySpkiBase64;
  final String? requestHash;
  final String? securityLevel;
  final int? certChainLength;
  final int durationMs;
  final Map<String, dynamic>? rawJson;

  bool get isDeviceIntegrityFailed =>
      errorCode == 'DEVICE_INTEGRITY_FAILED' ||
      serverError == 'device_integrity_failed';

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'httpStatus': httpStatus,
        'keyAlias': keyAlias,
        'hasSessionToken': sessionToken != null && sessionToken!.isNotEmpty,
        if (errorCode != null) 'errorCode': errorCode,
        if (serverError != null) 'serverError': serverError,
        'explanation': explanation,
        if (requestHash != null) 'requestHash': requestHash,
        if (securityLevel != null) 'securityLevel': securityLevel,
        if (certChainLength != null) 'certChainLength': certChainLength,
        'durationMs': durationMs,
      };
}

/// Result of `POST /api/v1/attest/assertion`.
class AttestAssertionResult {
  const AttestAssertionResult({
    required this.ok,
    required this.httpStatus,
    required this.keyAlias,
    required this.explanation,
    required this.durationMs,
    this.sessionToken,
    this.errorCode,
    this.serverError,
    this.clientDataBase64,
    this.rawJson,
  });

  final bool ok;
  final int httpStatus;
  final String keyAlias;
  final String? sessionToken;
  final String? errorCode;
  final String? serverError;
  final String explanation;
  final String? clientDataBase64;
  final int durationMs;
  final Map<String, dynamic>? rawJson;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'httpStatus': httpStatus,
        'keyAlias': keyAlias,
        'hasSessionToken': sessionToken != null && sessionToken!.isNotEmpty,
        if (errorCode != null) 'errorCode': errorCode,
        if (serverError != null) 'serverError': serverError,
        'explanation': explanation,
        'durationMs': durationMs,
      };
}

/// Result of `POST /api/v1/attest/internal-access`.
class InternalAccessResult {
  const InternalAccessResult({
    required this.ok,
    required this.httpStatus,
    required this.allowed,
    required this.customFirmware,
    required this.durationMs,
    this.errorCode,
    this.rawJson,
  });

  final bool ok;
  final int httpStatus;
  final bool allowed;
  final bool customFirmware;
  final String? errorCode;
  final int durationMs;
  final Map<String, dynamic>? rawJson;
}

/// Kind of VMS-issued phone certificate.
enum PhoneCertificateKind {
  permanent(1, 'permanent'),
  untilReset(2, 'until_reset');

  const PhoneCertificateKind(this.versionByte, this.apiName);

  final int versionByte;
  final String apiName;
}

/// Parsed VMS-signed phone certificate (139B permanent or 155B until_reset).
class PhoneCertificate {
  const PhoneCertificate({
    required this.tag,
    required this.version,
    required this.kind,
    required this.signerKeyId,
    required this.boardMacBytes,
    required this.phoneKeyBytes,
    required this.signatureBytes,
    required this.rawBytes,
    this.bootNumberBytes,
  });

  final int tag;
  final int version;
  final PhoneCertificateKind kind;
  final int signerKeyId;
  final Uint8List boardMacBytes;
  final Uint8List phoneKeyBytes;
  final Uint8List? bootNumberBytes;
  final Uint8List signatureBytes;
  final Uint8List rawBytes;

  String get boardMacHex => bytesToHex(boardMacBytes);
  String get phoneKeyHex => bytesToHex(phoneKeyBytes);
  String? get bootNumberHex =>
      bootNumberBytes == null ? null : bytesToHex(bootNumberBytes!);
  String get signatureHex => bytesToHex(signatureBytes);
  String get rawBase64 => base64Encode(rawBytes);

  /// Matches `certificateFits(mac, signerKeyId, bootNumber?)` (Module 1063).
  bool fits({
    required String boardMacHex,
    required int signerKeyId,
    String? bootNumberHex,
  }) {
    if (this.signerKeyId != signerKeyId) return false;
    if (this.boardMacHex != boardMacHex.trim().toLowerCase()) return false;
    if (kind == PhoneCertificateKind.untilReset) {
      if (bootNumberHex == null || bootNumberHex.trim().isEmpty) return false;
      return this.bootNumberHex == bootNumberHex.trim().toLowerCase();
    }
    return true;
  }

  /// Checks whether this certificate binds [phonePublicKeyUncompressed65].
  bool matchesPhoneKey(Uint8List phonePublicKeyUncompressed65) {
    if (phonePublicKeyUncompressed65.length != phoneKeyBytes.length) {
      return false;
    }
    for (var i = 0; i < phoneKeyBytes.length; i++) {
      if (phoneKeyBytes[i] != phonePublicKeyUncompressed65[i]) return false;
    }
    return true;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'tag': tag,
        'version': version,
        'kind': kind.apiName,
        'signerKeyId': signerKeyId,
        'boardMacHex': boardMacHex,
        'phoneKeyHex': phoneKeyHex,
        if (bootNumberHex != null) 'bootNumberHex': bootNumberHex,
        'signatureHex': signatureHex,
        'byteLength': rawBytes.length,
      };
}

/// Result of `POST /api/v1/attest/authorization-certificate`.
class PhoneCertificateRequestResult {
  const PhoneCertificateRequestResult({
    required this.ok,
    required this.httpStatus,
    required this.explanation,
    required this.durationMs,
    this.certificate,
    this.certificateBase64,
    this.kind,
    this.errorCode,
    this.rawJson,
  });

  final bool ok;
  final int httpStatus;
  final PhoneCertificate? certificate;
  final String? certificateBase64;
  final String? kind;
  final String? errorCode;
  final String explanation;
  final int durationMs;
  final Map<String, dynamic>? rawJson;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'httpStatus': httpStatus,
        if (kind != null) 'kind': kind,
        if (errorCode != null) 'errorCode': errorCode,
        'explanation': explanation,
        if (certificate != null) 'certificate': certificate!.toJson(),
        'durationMs': durationMs,
      };
}

/// Supported firmware targets for `POST /api/v1/firmware/approval` (Module 2104).
enum FirmwareTarget {
  mainPcb(1, 'mainPcb', 1966080),
  vcu(2, 'vcu', 3342336),
  lcd(3, 'lcd', 1966080),
  bms(4, 'bms', 3342336),
  controller(5, 'controller', 393202),
  pcu(6, 'pcu', 393202);

  const FirmwareTarget(this.code, this.apiName, this.maxFileSizeBytes);

  final int code;
  final String apiName;
  final int maxFileSizeBytes;

  static FirmwareTarget? fromCode(int code) {
    for (final t in FirmwareTarget.values) {
      if (t.code == code) return t;
    }
    return null;
  }

  static FirmwareTarget? fromApiName(String name) {
    for (final t in FirmwareTarget.values) {
      if (t.apiName == name) return t;
    }
    return null;
  }
}

/// Scope byte in a 112-byte VMS `FirmwareApproval` packet.
enum FirmwareApprovalScope {
  fleet(1, 'fleet'),
  boardSpecific(2, 'board_specific');

  const FirmwareApprovalScope(this.code, this.name);

  final int code;
  final String name;

  static FirmwareApprovalScope? fromCode(int code) {
    for (final s in FirmwareApprovalScope.values) {
      if (s.code == code) return s;
    }
    return null;
  }
}

/// Parsed 112-byte signed firmware approval (Module 2104).
class FirmwareApproval {
  const FirmwareApproval({
    required this.tag,
    required this.version,
    required this.signerKeyId,
    required this.target,
    required this.scope,
    required this.boardMacBytes,
    required this.fileSize,
    required this.sha256Bytes,
    required this.signatureBytes,
    required this.rawBytes,
  });

  final int tag;
  final int version;
  final int signerKeyId;
  final FirmwareTarget target;
  final FirmwareApprovalScope scope;
  final Uint8List boardMacBytes;
  final int fileSize;
  final Uint8List sha256Bytes;
  final Uint8List signatureBytes;
  final Uint8List rawBytes;

  String get boardMacHex => bytesToHex(boardMacBytes);
  String get sha256Hex => bytesToHex(sha256Bytes);
  String get signatureHex => bytesToHex(signatureBytes);
  String get rawBase64 => base64Encode(rawBytes);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'tag': tag,
        'version': version,
        'signerKeyId': signerKeyId,
        'target': target.apiName,
        'scope': scope.name,
        'boardMacHex': boardMacHex,
        'fileSize': fileSize,
        'sha256Hex': sha256Hex,
        'signatureHex': signatureHex,
        'byteLength': rawBytes.length,
      };
}

/// Result of `POST /api/v1/firmware/approval`.
class FirmwareApprovalResult {
  const FirmwareApprovalResult({
    required this.ok,
    required this.httpStatus,
    required this.explanation,
    required this.durationMs,
    this.approval,
    this.approvalBase64,
    this.errorCode,
    this.rawJson,
  });

  final bool ok;
  final int httpStatus;
  final FirmwareApproval? approval;
  final String? approvalBase64;
  final String? errorCode;
  final String explanation;
  final int durationMs;
  final Map<String, dynamic>? rawJson;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'httpStatus': httpStatus,
        if (errorCode != null) 'errorCode': errorCode,
        'explanation': explanation,
        if (approval != null) 'approval': approval!.toJson(),
        'durationMs': durationMs,
      };
}

/// Single board firmware entry inside `GET /api/v1/firmware` response.
class VmsFirmwareItem {
  const VmsFirmwareItem({
    required this.target,
    this.hash,
    this.url,
    this.size,
    this.sha256,
    this.approvalBase64,
    this.parsedApproval,
  });

  final String target;
  final String? hash;
  final String? url;
  final int? size;
  final String? sha256;
  final String? approvalBase64;
  final FirmwareApproval? parsedApproval;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'target': target,
        if (hash != null) 'hash': hash,
        if (url != null) 'url': url,
        if (size != null) 'size': size,
        if (sha256 != null) 'sha256': sha256,
        'hasApproval': approvalBase64 != null && approvalBase64!.isNotEmpty,
        if (parsedApproval != null) 'parsedApproval': parsedApproval!.toJson(),
      };
}

/// Classification of `GET /api/v1/firmware` response (`readFirmwareListAnswer`).
enum FirmwareListAnswerKind {
  release,
  none,
  failed,
}

/// Result of `GET /api/v1/firmware?beta=...&dev=...`.
class VmsFirmwareListResult {
  const VmsFirmwareListResult({
    required this.kind,
    required this.httpStatus,
    required this.explanation,
    required this.durationMs,
    this.version,
    this.releaseNote,
    this.firmwares = const <String, VmsFirmwareItem>{},
    this.rawJson,
  });

  final FirmwareListAnswerKind kind;
  final int httpStatus;
  final String? version;
  final String? releaseNote;
  final Map<String, VmsFirmwareItem> firmwares;
  final String explanation;
  final int durationMs;
  final Map<String, dynamic>? rawJson;

  bool get ok =>
      kind == FirmwareListAnswerKind.release ||
      kind == FirmwareListAnswerKind.none;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'kind': kind.name,
        'httpStatus': httpStatus,
        if (version != null) 'version': version,
        if (releaseNote != null) 'releaseNote': releaseNote,
        'firmwareTargets': firmwares.keys.toList(),
        'explanation': explanation,
        'durationMs': durationMs,
      };
}

/// Aggregated result from `VmsAttestClient.runFullRegistrationDiagnostic`.
class FullRegistrationDiagnosticResult {
  const FullRegistrationDiagnosticResult({
    required this.overallSuccess,
    required this.summary,
    required this.steps,
    required this.totalDurationMs,
    this.nonce,
    this.registerResult,
    this.assertionResult,
    this.firmwareListResult,
    this.phoneCertificateResult,
  });

  final bool overallSuccess;
  final String summary;
  final List<VmsStepReport> steps;
  final int totalDurationMs;
  final AttestNonceResponse? nonce;
  final AttestRegisterResult? registerResult;
  final AttestAssertionResult? assertionResult;
  final VmsFirmwareListResult? firmwareListResult;
  final PhoneCertificateRequestResult? phoneCertificateResult;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'overallSuccess': overallSuccess,
        'summary': summary,
        'totalDurationMs': totalDurationMs,
        'steps': steps.map((s) => s.toJson()).toList(growable: false),
      };
}

/// Derived session key and confirmation tag from `deriveCertifiedSession`.
class DerivedCertifiedSession {
  const DerivedCertifiedSession({
    required this.sessionKey,
    required this.sessionTag,
  });

  final Uint8List sessionKey;
  final Uint8List sessionTag;
}

// ==================== PURE-DART PARSERS & WIRE BUILDERS ====================

/// Decodes standard or unpadded base64url strings into bytes.
Uint8List base64UrlDecodeNormalized(String input) {
  final cleaned = input.trim();
  final normalized = base64Url.normalize(cleaned);
  return Uint8List.fromList(base64Url.decode(normalized));
}

/// Encodes bytes as base64url without trailing `=` padding.
String base64UrlEncodeNoPad(List<int> bytes) {
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// Extracts the 65-byte uncompressed SEC1 P-256 point (`0x04 || X || Y`) from
/// a 91-byte X.509 SPKI DER public key (`spkiToP256Point`, Module 1138).
Uint8List? spkiToP256Point(Uint8List spkiDer) {
  if (spkiDer.length != kP256SpkiDerBytes) return null;
  final point = Uint8List.fromList(
    spkiDer.sublist(kP256SpkiDerBytes - kP256UncompressedPointBytes),
  );
  if (point[0] != 0x04) return null;
  return point;
}

/// Computes the Play Integrity `requestHash` for `POST /attest/register`:
/// `base64url_nopad(SHA-256(utf8(nonce + publicKeySpkiBase64)))`.
String computePlayIntegrityRequestHash({
  required String nonce,
  required String publicKeySpkiBase64,
}) {
  final digest = sha256.convert(utf8.encode('$nonce$publicKeySpkiBase64'));
  return base64UrlEncodeNoPad(digest.bytes);
}

/// Parses a binary `PhoneCertificate` (139B permanent or 155B until_reset).
/// Returns `null` if the wire bytes fail structural validation (Module 1063).
PhoneCertificate? parsePhoneCertificate(Uint8List bytes) {
  if (bytes.length != kPhoneCertificatePermanentBytes &&
      bytes.length != kPhoneCertificateUntilResetBytes) {
    return null;
  }
  final tag = bytes[0];
  final version = bytes[1];
  if (tag != kSignedPhoneCertificateTag) return null;

  final PhoneCertificateKind kind;
  if (version == PhoneCertificateKind.permanent.versionByte &&
      bytes.length == kPhoneCertificatePermanentBytes) {
    kind = PhoneCertificateKind.permanent;
  } else if (version == PhoneCertificateKind.untilReset.versionByte &&
      bytes.length == kPhoneCertificateUntilResetBytes) {
    kind = PhoneCertificateKind.untilReset;
  } else {
    return null;
  }

  final signerKeyId = (bytes[2] << 8) | bytes[3];
  if (signerKeyId == 0) return null;

  final boardMac = Uint8List.fromList(bytes.sublist(4, 10));
  final phoneKey = Uint8List.fromList(bytes.sublist(10, 75));
  if (phoneKey[0] != 0x04) return null;

  final Uint8List? bootNumber;
  final Uint8List signature;
  if (kind == PhoneCertificateKind.permanent) {
    bootNumber = null;
    signature = Uint8List.fromList(bytes.sublist(75, 139));
  } else {
    bootNumber = Uint8List.fromList(bytes.sublist(75, 91));
    signature = Uint8List.fromList(bytes.sublist(91, 155));
  }

  return PhoneCertificate(
    tag: tag,
    version: version,
    kind: kind,
    signerKeyId: signerKeyId,
    boardMacBytes: boardMac,
    phoneKeyBytes: phoneKey,
    bootNumberBytes: bootNumber,
    signatureBytes: signature,
    rawBytes: Uint8List.fromList(bytes),
  );
}

/// Decodes a base64 `PhoneCertificate` and parses it via [parsePhoneCertificate].
PhoneCertificate? parsePhoneCertificateBase64(String b64) {
  try {
    final raw = Uint8List.fromList(base64Decode(b64.trim()));
    return parsePhoneCertificate(raw);
  } catch (_) {
    return null;
  }
}

/// Parses a 112-byte signed `FirmwareApproval` packet (Module 2104).
/// Returns `null` if any structural or size constraint fails.
FirmwareApproval? parseFirmwareApproval(Uint8List bytes) {
  if (bytes.length != kFirmwareApprovalBytes) return null;

  final tag = bytes[0];
  final version = bytes[1];
  if (tag != kSignedFirmwareApprovalTag || version != 0x01) return null;

  final signerKeyId = (bytes[2] << 8) | bytes[3];
  if (signerKeyId == 0) return null;

  final target = FirmwareTarget.fromCode(bytes[4]);
  if (target == null) return null;

  final scope = FirmwareApprovalScope.fromCode(bytes[5]);
  if (scope == null) return null;

  final boardMac = Uint8List.fromList(bytes.sublist(6, 12));
  if (scope == FirmwareApprovalScope.fleet) {
    final allZero = boardMac.every((b) => b == 0);
    if (!allZero) return null;
  }

  final fileSize =
      (bytes[12] << 24) | (bytes[13] << 16) | (bytes[14] << 8) | bytes[15];
  if (fileSize <= 0 || fileSize > target.maxFileSizeBytes) return null;

  final sha256Bytes = Uint8List.fromList(bytes.sublist(16, 48));
  final signatureBytes = Uint8List.fromList(bytes.sublist(48, 112));

  return FirmwareApproval(
    tag: tag,
    version: version,
    signerKeyId: signerKeyId,
    target: target,
    scope: scope,
    boardMacBytes: boardMac,
    fileSize: fileSize,
    sha256Bytes: sha256Bytes,
    signatureBytes: signatureBytes,
    rawBytes: Uint8List.fromList(bytes),
  );
}

/// Decodes a base64 `FirmwareApproval` and parses it via [parseFirmwareApproval].
FirmwareApproval? parseFirmwareApprovalBase64(String b64) {
  try {
    final raw = Uint8List.fromList(base64Decode(b64.trim()));
    return parseFirmwareApproval(raw);
  } catch (_) {
    return null;
  }
}

/// Parses `OWNER_CHARACTERISTIC_UUID` (`02bf5f92`) read payload (Module 1062).
OwnerReadFrame? parseOwnerRead(Uint8List bytes) {
  if (bytes.length < 3) return null;
  final protocolVersion = bytes[0];
  if (protocolVersion != kBleAccessProtocolVersion) return null;

  final state = OwnerReadState.fromCode(bytes[1]);
  if (state == null) return null;

  final rawResultCode = bytes[2];
  final result = BleAccessResult.fromCode(rawResultCode);

  switch (state) {
    case OwnerReadState.challenge:
      if (bytes.length != 19) return null;
      return OwnerReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
        bikeNonce: Uint8List.fromList(bytes.sublist(3, 19)),
      );
    case OwnerReadState.authenticated:
      if (bytes.length != 19) return null;
      return OwnerReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
        bikeTag: Uint8List.fromList(bytes.sublist(3, 19)),
      );
    case OwnerReadState.locked:
      if (bytes.length != 3) return null;
      return OwnerReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
      );
  }
}

/// Parses `CERTIFIED_AUTHORIZATION_CHARACTERISTIC_UUID` (`c01675ec`) read payload
/// (Module 1062).
AuthorizationReadFrame? parseAuthorizationRead(Uint8List bytes) {
  if (bytes.length < 3) return null;
  final protocolVersion = bytes[0];
  if (protocolVersion != kBleAccessProtocolVersion) return null;

  final state = AuthorizationReadState.fromCode(bytes[1]);
  if (state == null) return null;

  final rawResultCode = bytes[2];
  final result = BleAccessResult.fromCode(rawResultCode);

  switch (state) {
    case AuthorizationReadState.locked:
      if (bytes.length != 3) return null;
      return AuthorizationReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
      );
    case AuthorizationReadState.authorization:
      if (bytes.length != 43) return null;
      final signerKeyId = (bytes[3] << 8) | bytes[4];
      return AuthorizationReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
        signerKeyId: signerKeyId,
        boardMac: Uint8List.fromList(bytes.sublist(5, 11)),
        challengeNonce: Uint8List.fromList(bytes.sublist(11, 27)),
        bootNumber: Uint8List.fromList(bytes.sublist(27, 43)),
      );
    case AuthorizationReadState.pairing:
      if (bytes.length != 108) return null;
      final signerKeyId = (bytes[3] << 8) | bytes[4];
      return AuthorizationReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
        signerKeyId: signerKeyId,
        boardMac: Uint8List.fromList(bytes.sublist(5, 11)),
        challengeNonce: Uint8List.fromList(bytes.sublist(11, 27)),
        bikeKey: Uint8List.fromList(bytes.sublist(27, 92)),
        bootNumber: Uint8List.fromList(bytes.sublist(92, 108)),
      );
    case AuthorizationReadState.authorized:
      if (bytes.length != 19) return null;
      return AuthorizationReadFrame(
        protocolVersion: protocolVersion,
        state: state,
        result: result,
        rawResultCode: rawResultCode,
        sessionTag: Uint8List.fromList(bytes.sublist(3, 19)),
      );
  }
}

/// Parses `GET /api/v1/firmware` HTTP status + JSON body (Module 1278).
VmsFirmwareListResult readFirmwareListAnswer({
  required int statusCode,
  required Map<String, dynamic>? json,
  required int durationMs,
}) {
  if (statusCode == 404) {
    return VmsFirmwareListResult(
      kind: FirmwareListAnswerKind.none,
      httpStatus: statusCode,
      explanation: 'VMS returned HTTP 404 (no firmware release available for channel).',
      durationMs: durationMs,
      rawJson: json,
    );
  }

  if (statusCode >= 200 &&
      statusCode <= 299 &&
      json != null &&
      json['version'] is String) {
    final version = json['version'] as String;
    final releaseNote = json['releaseNote']?.toString();
    final firmwaresMap = <String, VmsFirmwareItem>{};
    final rawFirmwares = json['firmwares'];
    if (rawFirmwares is Map) {
      for (final entry in rawFirmwares.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (value is Map) {
          final approvalB64 = value['approval']?.toString();
          firmwaresMap[key] = VmsFirmwareItem(
            target: key,
            hash: value['hash']?.toString(),
            url: value['url']?.toString(),
            size: value['size'] is num ? (value['size'] as num).toInt() : null,
            sha256: value['sha256']?.toString(),
            approvalBase64: approvalB64,
            parsedApproval:
                approvalB64 == null ? null : parseFirmwareApprovalBase64(approvalB64),
          );
        }
      }
    }

    return VmsFirmwareListResult(
      kind: FirmwareListAnswerKind.release,
      httpStatus: statusCode,
      version: version,
      releaseNote: releaseNote,
      firmwares: Map<String, VmsFirmwareItem>.unmodifiable(firmwaresMap),
      explanation:
          'Received firmware release $version (${firmwaresMap.length} targets).',
      durationMs: durationMs,
      rawJson: json,
    );
  }

  final serverError = json?['error']?.toString();
  return VmsFirmwareListResult(
    kind: FirmwareListAnswerKind.failed,
    httpStatus: statusCode,
    explanation: statusCode == 401 || statusCode == 403
        ? 'VMS rejected firmware list request (HTTP $statusCode${serverError != null ? ', error=$serverError' : ''}). Valid attested Bearer session (and X-Google-ID-Token for dev channel) is required.'
        : 'Firmware list request failed with HTTP $statusCode${serverError != null ? ' ($serverError)' : ''}.',
    durationMs: durationMs,
    rawJson: json,
  );
}

/// Builds the 59-byte message signed by the phone P-256 key when requesting a
/// phone certificate from `POST /api/v1/attest/authorization-certificate`
/// (`buildCertificateRequestMessage`, Module 1137).
Uint8List buildCertificateRequestMessage({
  int protocol = 1,
  required int signerKeyId,
  required Uint8List boardMac6,
  required Uint8List nonce32,
  required Uint8List bootNumber16,
}) {
  if (boardMac6.length != 6) {
    throw ArgumentError.value(boardMac6.length, 'boardMac6', 'Must be 6 bytes');
  }
  if (nonce32.length != 32) {
    throw ArgumentError.value(nonce32.length, 'nonce32', 'Must be 32 bytes');
  }
  if (bootNumber16.length != 16) {
    throw ArgumentError.value(
      bootNumber16.length,
      'bootNumber16',
      'Must be 16 bytes',
    );
  }
  if (signerKeyId <= 0 || signerKeyId > 0xFFFF) {
    throw ArgumentError.value(signerKeyId, 'signerKeyId', 'Must be uint16 > 0');
  }

  final out = Uint8List(kCertificateRequestMessageBytes);
  out[0] = kSignedCertificateRequestTag;
  out[1] = 0x02;
  out[2] = protocol & 0xFF;
  out[3] = (signerKeyId >> 8) & 0xFF;
  out[4] = signerKeyId & 0xFF;
  out.setRange(5, 11, boardMac6);
  out.setRange(11, 43, nonce32);
  out.setRange(43, 59, bootNumber16);
  return out;
}

/// Computes the 16-byte owner authentication tag (`DBowner-phone` / `DBowner-bike`).
Uint8List computeOwnerTag({
  required String label,
  required Uint8List passwordBytes,
  required Uint8List bikeNonce16,
  required Uint8List phoneNonce16,
}) {
  if (bikeNonce16.length != 16) {
    throw ArgumentError.value(bikeNonce16.length, 'bikeNonce16', 'Must be 16B');
  }
  if (phoneNonce16.length != 16) {
    throw ArgumentError.value(
      phoneNonce16.length,
      'phoneNonce16',
      'Must be 16B',
    );
  }
  final labelBytes = ascii.encode(label);
  final msg = Uint8List(labelBytes.length + 1 + 16 + 16);
  msg.setRange(0, labelBytes.length, labelBytes);
  msg[labelBytes.length] = kBleAccessProtocolVersion;
  msg.setRange(labelBytes.length + 1, labelBytes.length + 17, bikeNonce16);
  msg.setRange(labelBytes.length + 17, labelBytes.length + 33, phoneNonce16);

  final mac = Hmac(sha256, passwordBytes).convert(msg);
  return Uint8List.fromList(mac.bytes.sublist(0, 16));
}

/// Builds the 32-byte `OWNER_CHARACTERISTIC_UUID` write payload:
/// `phoneNonce (16B) || phoneTag (16B)`.
Uint8List buildOwnerProof({
  required Uint8List passwordBytes,
  required Uint8List bikeNonce16,
  required Uint8List phoneNonce16,
}) {
  final phoneTag = computeOwnerTag(
    label: 'DBowner-phone',
    passwordBytes: passwordBytes,
    bikeNonce16: bikeNonce16,
    phoneNonce16: phoneNonce16,
  );
  final out = Uint8List(32);
  out.setRange(0, 16, phoneNonce16);
  out.setRange(16, 32, phoneTag);
  return out;
}

/// Builds the 89-byte authorization transcript signed by the phone key
/// (`buildAuthorizationSignedMessage`, Module 1062).
Uint8List buildAuthorizationSignedMessage({
  required Uint8List boardMac6,
  required Uint8List bikeNonce16,
  required Uint8List phoneNonce16,
  required Uint8List challengeNonce16,
  required Uint8List certificateBytes,
}) {
  if (boardMac6.length != 6) {
    throw ArgumentError.value(boardMac6.length, 'boardMac6', 'Must be 6B');
  }
  if (bikeNonce16.length != 16) {
    throw ArgumentError.value(bikeNonce16.length, 'bikeNonce16', 'Must be 16B');
  }
  if (phoneNonce16.length != 16) {
    throw ArgumentError.value(
      phoneNonce16.length,
      'phoneNonce16',
      'Must be 16B',
    );
  }
  if (challengeNonce16.length != 16) {
    throw ArgumentError.value(
      challengeNonce16.length,
      'challengeNonce16',
      'Must be 16B',
    );
  }

  final certHash = sha256.convert(certificateBytes).bytes;
  final out = Uint8List(kAuthorizationSignedMessageBytes);
  out[0] = kSignedAuthorizationRequestTag;
  out[1] = 0x01;
  out[2] = kBleAccessProtocolVersion;
  out.setRange(3, 9, boardMac6);
  out.setRange(9, 25, bikeNonce16);
  out.setRange(25, 41, phoneNonce16);
  out.setRange(41, 57, challengeNonce16);
  out.setRange(57, 89, certHash);
  return out;
}

/// Builds the BLE write payload for `CERTIFIED_AUTHORIZATION_CHARACTERISTIC_UUID`
/// (`buildAuthorizationRequest`, Module 1062).
///
/// Android (`plain`, [iosAuthenticatorData] == null):
///   `flags0(1B) || cert(139|155B) || rawSig(64B)` -> 204B or 220B.
/// iOS (`assertion`, [iosAuthenticatorData] != null, 37..255B):
///   `flags0(1B) || authData.len(1B) || cert(139|155B) || authData || rawSig(64B)`.
Uint8List buildAuthorizationRequest({
  required Uint8List certificateBytes,
  required Uint8List rawSignature64,
  Uint8List? iosAuthenticatorData,
}) {
  if (certificateBytes.length != kPhoneCertificatePermanentBytes &&
      certificateBytes.length != kPhoneCertificateUntilResetBytes) {
    throw ArgumentError.value(
      certificateBytes.length,
      'certificateBytes',
      'Must be 139B or 155B',
    );
  }
  if (rawSignature64.length != kP256RawSignatureBytes) {
    throw ArgumentError.value(
      rawSignature64.length,
      'rawSignature64',
      'Must be 64B raw P-256 signature',
    );
  }

  final isUntilReset =
      certificateBytes.length == kPhoneCertificateUntilResetBytes;
  final isAssertion = iosAuthenticatorData != null;

  final flags0 = kSignedAuthorizationRequestTag |
      (isUntilReset ? 0x40 : 0x00) |
      (isAssertion ? 0x80 : 0x00);

  if (!isAssertion) {
    final out = Uint8List(1 + certificateBytes.length + kP256RawSignatureBytes);
    out[0] = flags0;
    out.setRange(1, 1 + certificateBytes.length, certificateBytes);
    out.setRange(
      1 + certificateBytes.length,
      out.length,
      rawSignature64,
    );
    return out;
  }

  if (iosAuthenticatorData.length < 37 || iosAuthenticatorData.length > 255) {
    throw ArgumentError.value(
      iosAuthenticatorData.length,
      'iosAuthenticatorData',
      'Must be 37..255 bytes',
    );
  }

  final out = Uint8List(
    2 +
        certificateBytes.length +
        iosAuthenticatorData.length +
        kP256RawSignatureBytes,
  );
  out[0] = flags0;
  out[1] = iosAuthenticatorData.length;
  var offset = 2;
  out.setRange(offset, offset + certificateBytes.length, certificateBytes);
  offset += certificateBytes.length;
  out.setRange(offset, offset + iosAuthenticatorData.length, iosAuthenticatorData);
  offset += iosAuthenticatorData.length;
  out.setRange(offset, offset + kP256RawSignatureBytes, rawSignature64);
  return out;
}

/// RFC 5869 HKDF-SHA256 key derivation.
Uint8List hkdfSha256({
  required Uint8List ikm,
  required Uint8List salt,
  required Uint8List info,
  required int length,
}) {
  if (length <= 0 || length > 255 * 32) {
    throw ArgumentError.value(length, 'length', 'Must be in 1..8160');
  }
  final effectiveSalt = salt.isEmpty ? Uint8List(32) : salt;
  final prk = Hmac(sha256, effectiveSalt).convert(ikm).bytes;

  final okm = Uint8List(length);
  var offset = 0;
  var prevT = const <int>[];
  var counter = 1;
  while (offset < length) {
    final input = BytesBuilder(copy: false)
      ..add(prevT)
      ..add(info)
      ..addByte(counter);
    prevT = Hmac(sha256, prk).convert(input.toBytes()).bytes;
    final toCopy = (length - offset) < prevT.length ? (length - offset) : prevT.length;
    okm.setRange(offset, offset + toCopy, prevT);
    offset += toCopy;
    counter++;
  }
  return okm;
}

/// Derives the 32-byte `sessionKey` and 16-byte `sessionTag` from owner password
/// bytes and the 89-byte authorization transcript (`deriveSession`, Module 1062).
DerivedCertifiedSession deriveCertifiedSession({
  required Uint8List passwordBytes,
  required Uint8List authTranscript89,
}) {
  if (authTranscript89.length != kAuthorizationSignedMessageBytes) {
    throw ArgumentError.value(
      authTranscript89.length,
      'authTranscript89',
      'Must be 89 bytes',
    );
  }
  final h = Uint8List.fromList(sha256.convert(authTranscript89).bytes);
  final sessionKey = hkdfSha256(
    ikm: passwordBytes,
    salt: h,
    info: Uint8List.fromList(ascii.encode('DBsession-key')),
    length: 32,
  );
  final confirmMsg = BytesBuilder(copy: false)
    ..add(ascii.encode('DBsession-confirm'))
    ..add(h);
  final confirmMac = Hmac(sha256, sessionKey).convert(confirmMsg.toBytes()).bytes;
  final sessionTag = Uint8List.fromList(confirmMac.sublist(0, 16));
  return DerivedCertifiedSession(
    sessionKey: sessionKey,
    sessionTag: sessionTag,
  );
}

/// Splits [payload] into MTU-sized write chunks (`min(mtu - 3, 512)`).
List<Uint8List> splitForMtu(Uint8List payload, {int mtu = 517}) {
  final rawMax = mtu - kAttWriteOverheadBytes;
  final chunkSize = rawMax < 20
      ? 20
      : (rawMax > kAttValueMaxBytes ? kAttValueMaxBytes : rawMax);
  if (payload.isEmpty) return <Uint8List>[Uint8List(0)];

  final chunks = <Uint8List>[];
  for (var i = 0; i < payload.length; i += chunkSize) {
    final end = (i + chunkSize) > payload.length ? payload.length : (i + chunkSize);
    chunks.add(Uint8List.fromList(payload.sublist(i, end)));
  }
  return chunks;
}

/// Constant-time equality comparison for MAC tags and cryptographic digests.
bool constantTimeEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
