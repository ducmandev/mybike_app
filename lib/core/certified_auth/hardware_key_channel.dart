import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// MethodChannel name for the isolated Android Keystore / Key Attestation bridge.
const String kCertifiedKeyAttestationChannelName =
    'vn.mybike.mybike_app/certified_key_attestation';

/// Default Android Keystore alias used by the isolated Certified Auth Lab.
const String kDefaultCertifiedKeyAlias = 'mybike_certified_auth_p256';

/// Typed exception thrown by [HardwareKeyService] implementations.
class HardwareKeyException implements Exception {
  const HardwareKeyException({
    required this.code,
    required this.message,
    this.details,
  });

  final String code;
  final String message;
  final Object? details;

  bool get isUnsupportedPlatform => code == 'UNSUPPORTED_PLATFORM';
  bool get isKeyNotFound => code == 'KEY_NOT_FOUND';

  @override
  String toString() => 'HardwareKeyException($code): $message';
}

/// Metadata and public key material for an Android Keystore EC P-256 key.
@immutable
class HardwareKeyInfo {
  const HardwareKeyInfo({
    required this.exists,
    required this.alias,
    this.publicKeySpkiBase64,
    this.publicKeyUncompressedHex,
    this.certChainBase64 = const <String>[],
    this.securityLevel = 'NONE',
    this.created = false,
  });

  final bool exists;
  final String alias;
  final String? publicKeySpkiBase64;
  final String? publicKeyUncompressedHex;
  final List<String> certChainBase64;
  final String securityLevel;
  final bool created;

  /// True when Android Keystore reports hardware-backed storage (StrongBox or TEE).
  bool get isHardwareBacked =>
      securityLevel == 'STRONGBOX' ||
      securityLevel == 'TEE' ||
      securityLevel == 'UNKNOWN_SECURE';

  /// Decoded X.509 SubjectPublicKeyInfo (DER) bytes, if present.
  Uint8List? get publicKeySpkiBytes {
    final encoded = publicKeySpkiBase64;
    if (encoded == null || encoded.isEmpty) return null;
    return Uint8List.fromList(base64Decode(encoded));
  }

  /// Decoded 65-byte uncompressed SEC1 EC point (`0x04 || X || Y`), if present.
  Uint8List? get publicKeyUncompressedBytes {
    final hex = publicKeyUncompressedHex;
    if (hex == null || hex.isEmpty) return null;
    return hexToBytes(hex);
  }

  factory HardwareKeyInfo.fromMap(
    Map<Object?, Object?> map, {
    String? fallbackAlias,
    bool defaultExists = false,
  }) {
    final alias = (map['alias'] as String?) ?? fallbackAlias ?? '';
    final created = map['created'] == true;
    final exists = map.containsKey('exists')
        ? map['exists'] == true
        : (created || defaultExists);

    final rawChain = map['certChainBase64'];
    final certChain = <String>[];
    if (rawChain is List) {
      for (final item in rawChain) {
        if (item is String && item.isNotEmpty) {
          certChain.add(item);
        }
      }
    }

    return HardwareKeyInfo(
      exists: exists,
      alias: alias,
      publicKeySpkiBase64: map['publicKeySpkiBase64'] as String?,
      publicKeyUncompressedHex: map['publicKeyUncompressedHex'] as String?,
      certChainBase64: List<String>.unmodifiable(certChain),
      securityLevel: (map['securityLevel'] as String?) ?? 'UNKNOWN',
      created: created,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'exists': exists,
        'alias': alias,
        'publicKeySpkiBase64': publicKeySpkiBase64,
        'publicKeyUncompressedHex': publicKeyUncompressedHex,
        'certChainBase64': certChainBase64,
        'certChainLength': certChainBase64.length,
        'securityLevel': securityLevel,
        'created': created,
      };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HardwareKeyInfo &&
        other.exists == exists &&
        other.alias == alias &&
        other.publicKeySpkiBase64 == publicKeySpkiBase64 &&
        other.publicKeyUncompressedHex == publicKeyUncompressedHex &&
        listEquals(other.certChainBase64, certChainBase64) &&
        other.securityLevel == securityLevel &&
        other.created == created;
  }

  @override
  int get hashCode => Object.hash(
        exists,
        alias,
        publicKeySpkiBase64,
        publicKeyUncompressedHex,
        Object.hashAll(certChainBase64),
        securityLevel,
        created,
      );

  @override
  String toString() =>
      'HardwareKeyInfo(alias: $alias, exists: $exists, securityLevel: $securityLevel, certs: ${certChainBase64.length})';
}

/// Result of signing a payload with an Android Keystore ECDSA P-256 key.
@immutable
class HardwareSignature {
  const HardwareSignature({
    required this.derSignatureBase64,
    required this.rawSignature64Base64,
    required this.rawSignature64Hex,
  });

  final String derSignatureBase64;
  final String rawSignature64Base64;
  final String rawSignature64Hex;

  /// Raw ASN.1 DER signature bytes returned by `SHA256withECDSA`.
  Uint8List get derBytes => Uint8List.fromList(base64Decode(derSignatureBase64));

  /// Raw 64-byte big-endian `r || s` ECDSA P-256 signature bytes.
  Uint8List get raw64Bytes =>
      Uint8List.fromList(base64Decode(rawSignature64Base64));

  factory HardwareSignature.fromMap(Map<Object?, Object?> map) {
    final derBase64 = map['derSignatureBase64'] as String?;
    final rawBase64 = map['rawSignature64Base64'] as String?;
    final rawHex = map['rawSignature64Hex'] as String?;

    if (derBase64 == null || derBase64.isEmpty) {
      throw const HardwareKeyException(
        code: 'INVALID_RESPONSE',
        message: 'Native signPayload response missing derSignatureBase64',
      );
    }

    if (rawBase64 != null &&
        rawBase64.isNotEmpty &&
        rawHex != null &&
        rawHex.isNotEmpty) {
      return HardwareSignature(
        derSignatureBase64: derBase64,
        rawSignature64Base64: rawBase64,
        rawSignature64Hex: rawHex,
      );
    }

    // Fallback: derive raw 64B `r || s` in pure Dart if only DER was supplied.
    final raw64 = derSignatureToRaw64(Uint8List.fromList(base64Decode(derBase64)));
    return HardwareSignature(
      derSignatureBase64: derBase64,
      rawSignature64Base64: base64Encode(raw64),
      rawSignature64Hex: bytesToHex(raw64),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'derSignatureBase64': derSignatureBase64,
        'rawSignature64Base64': rawSignature64Base64,
        'rawSignature64Hex': rawSignature64Hex,
      };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HardwareSignature &&
        other.derSignatureBase64 == derSignatureBase64 &&
        other.rawSignature64Base64 == rawSignature64Base64 &&
        other.rawSignature64Hex == rawSignature64Hex;
  }

  @override
  int get hashCode => Object.hash(
        derSignatureBase64,
        rawSignature64Base64,
        rawSignature64Hex,
      );

  @override
  String toString() =>
      'HardwareSignature(raw64Hex: ${rawSignature64Hex.length} chars)';
}

/// Abstract interface for Android Keystore P-256 key attestation and signing.
abstract class HardwareKeyService {
  /// Generates (or replaces) an EC P-256 keypair in Android Keystore.
  ///
  /// Provide at most one of [challenge] or [challengeBase64] to attach an
  /// Android Key Attestation challenge.
  Future<HardwareKeyInfo> generateKey({
    String alias = kDefaultCertifiedKeyAlias,
    Uint8List? challenge,
    String? challengeBase64,
  });

  /// Returns metadata about an existing key without creating one.
  Future<HardwareKeyInfo> getKeyInfo({
    String alias = kDefaultCertifiedKeyAlias,
  });

  /// Signs [payload] using `SHA256withECDSA` and returns DER + raw 64B `r || s`.
  Future<HardwareSignature> signPayload({
    required Uint8List payload,
    String alias = kDefaultCertifiedKeyAlias,
  });

  /// Deletes [alias] from Android Keystore. Returns `true` if it existed.
  Future<bool> deleteKey({
    String alias = kDefaultCertifiedKeyAlias,
  });
}

/// Production [HardwareKeyService] backed by the Android MethodChannel
/// `vn.mybike.mybike_app/certified_key_attestation`.
class MethodChannelHardwareKeyService implements HardwareKeyService {
  MethodChannelHardwareKeyService({
    MethodChannel? channel,
    bool Function()? isSupportedPlatform,
  })  : _channel = channel ??
            const MethodChannel(kCertifiedKeyAttestationChannelName),
        _isSupportedPlatform = isSupportedPlatform ?? _defaultIsAndroid;

  final MethodChannel _channel;
  final bool Function() _isSupportedPlatform;

  static bool _defaultIsAndroid() =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  void _ensureSupported() {
    if (!_isSupportedPlatform()) {
      throw const HardwareKeyException(
        code: 'UNSUPPORTED_PLATFORM',
        message:
            'Android Keystore / Key Attestation is only available on Android devices.',
      );
    }
  }

  void _validateAlias(String alias) {
    if (alias.trim().isEmpty) {
      throw const HardwareKeyException(
        code: 'INVALID_ARGUMENT',
        message: 'Key alias must be a non-empty string.',
      );
    }
  }

  @override
  Future<HardwareKeyInfo> generateKey({
    String alias = kDefaultCertifiedKeyAlias,
    Uint8List? challenge,
    String? challengeBase64,
  }) async {
    _ensureSupported();
    _validateAlias(alias);

    if (challenge != null && challengeBase64 != null) {
      throw const HardwareKeyException(
        code: 'INVALID_ARGUMENT',
        message: 'Provide either challenge or challengeBase64, not both.',
      );
    }

    final resolvedChallengeBase64 =
        challenge != null ? base64Encode(challenge) : challengeBase64;

    final result = await _invokeMap('generateKey', <String, dynamic>{
      'alias': alias.trim(),
      if (resolvedChallengeBase64 != null && resolvedChallengeBase64.isNotEmpty)
        'challengeBase64': resolvedChallengeBase64,
    });

    return HardwareKeyInfo.fromMap(
      result,
      fallbackAlias: alias.trim(),
      defaultExists: true,
    );
  }

  @override
  Future<HardwareKeyInfo> getKeyInfo({
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    _ensureSupported();
    _validateAlias(alias);

    final result = await _invokeMap('getKeyInfo', <String, dynamic>{
      'alias': alias.trim(),
    });

    return HardwareKeyInfo.fromMap(
      result,
      fallbackAlias: alias.trim(),
      defaultExists: false,
    );
  }

  @override
  Future<HardwareSignature> signPayload({
    required Uint8List payload,
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    _ensureSupported();
    _validateAlias(alias);

    final result = await _invokeMap('signPayload', <String, dynamic>{
      'alias': alias.trim(),
      'payloadBase64': base64Encode(payload),
    });

    return HardwareSignature.fromMap(result);
  }

  @override
  Future<bool> deleteKey({
    String alias = kDefaultCertifiedKeyAlias,
  }) async {
    _ensureSupported();
    _validateAlias(alias);

    final result = await _invokeMap('deleteKey', <String, dynamic>{
      'alias': alias.trim(),
    });

    return result['deleted'] == true;
  }

  Future<Map<Object?, Object?>> _invokeMap(
    String method,
    Map<String, dynamic> arguments,
  ) async {
    try {
      final raw = await _channel.invokeMethod<Object?>(method, arguments);
      if (raw is Map<Object?, Object?>) {
        return raw;
      }
      throw HardwareKeyException(
        code: 'INVALID_RESPONSE',
        message: 'Expected map response from $method, got ${raw.runtimeType}.',
      );
    } on MissingPluginException catch (e) {
      throw HardwareKeyException(
        code: 'UNSUPPORTED_PLATFORM',
        message:
            'Android Keystore channel is not registered on this platform ($method).',
        details: e.message,
      );
    } on PlatformException catch (e) {
      throw HardwareKeyException(
        code: e.code,
        message: e.message ?? 'Native Keystore call $method failed.',
        details: e.details,
      );
    }
  }
}

/// Converts an ECDSA P-256 ASN.1 DER signature (`SEQUENCE { INTEGER r, INTEGER s }`)
/// into the exact 64-byte big-endian `r || s` representation.
///
/// Throws [FormatException] if [derBytes] is not a valid P-256 DER signature.
Uint8List derSignatureToRaw64(Uint8List derBytes) {
  const coordinateSize = 32;

  if (derBytes.length < 8 || derBytes[0] != 0x30) {
    throw const FormatException(
      'Invalid ECDSA DER signature: missing SEQUENCE tag (0x30).',
    );
  }

  final seqLen = _readDerLength(derBytes, 1);
  var offset = seqLen.nextOffset;
  final seqEnd = offset + seqLen.length;
  if (seqEnd > derBytes.length) {
    throw const FormatException(
      'Invalid ECDSA DER signature: SEQUENCE length exceeds buffer.',
    );
  }

  final rPart = _readDerInteger(derBytes, offset, seqEnd);
  offset = rPart.nextOffset;

  final sPart = _readDerInteger(derBytes, offset, seqEnd);
  offset = sPart.nextOffset;

  if (offset != seqEnd) {
    throw const FormatException(
      'Invalid ECDSA DER signature: trailing bytes inside SEQUENCE.',
    );
  }

  final raw = Uint8List(coordinateSize * 2);
  _copyUnsignedIntegerFixed(rPart.bytes, raw, 0, coordinateSize);
  _copyUnsignedIntegerFixed(sPart.bytes, raw, coordinateSize, coordinateSize);
  return raw;
}

class _DerLength {
  const _DerLength(this.length, this.nextOffset);
  final int length;
  final int nextOffset;
}

class _DerInteger {
  const _DerInteger(this.bytes, this.nextOffset);
  final Uint8List bytes;
  final int nextOffset;
}

_DerLength _readDerLength(Uint8List data, int offset) {
  if (offset >= data.length) {
    throw const FormatException('Invalid DER length: unexpected end of data.');
  }
  final first = data[offset];
  if (first < 0x80) {
    return _DerLength(first, offset + 1);
  }
  final numBytes = first & 0x7F;
  if (numBytes == 0 || numBytes > 4 || offset + 1 + numBytes > data.length) {
    throw const FormatException('Invalid DER long-form length.');
  }
  var length = 0;
  for (var i = 0; i < numBytes; i++) {
    length = (length << 8) | data[offset + 1 + i];
  }
  return _DerLength(length, offset + 1 + numBytes);
}

_DerInteger _readDerInteger(Uint8List data, int offset, int limit) {
  if (offset >= limit || data[offset] != 0x02) {
    throw const FormatException(
      'Invalid ECDSA DER signature: expected INTEGER tag (0x02).',
    );
  }
  final len = _readDerLength(data, offset + 1);
  final valueStart = len.nextOffset;
  final valueEnd = valueStart + len.length;
  if (len.length <= 0 || valueEnd > limit) {
    throw const FormatException(
      'Invalid ECDSA DER signature: truncated INTEGER value.',
    );
  }
  return _DerInteger(
    Uint8List.sublistView(data, valueStart, valueEnd),
    valueEnd,
  );
}

void _copyUnsignedIntegerFixed(
  Uint8List src,
  Uint8List dst,
  int dstOffset,
  int targetLen,
) {
  var firstNonZero = 0;
  while (firstNonZero < src.length && src[firstNonZero] == 0) {
    firstNonZero++;
  }
  final significantLen = src.length - firstNonZero;
  if (significantLen > targetLen) {
    throw FormatException(
      'ECDSA integer exceeds $targetLen bytes (got $significantLen).',
    );
  }
  final padOffset = dstOffset + (targetLen - significantLen);
  dst.setRange(padOffset, padOffset + significantLen, src, firstNonZero);
}

/// Standard 26-byte X.509 SubjectPublicKeyInfo (DER) prefix for EC P-256 (`secp256r1`).
const List<int> kP256SpkiPrefix = <int>[
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86,
  0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a,
  0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03,
  0x42, 0x00,
];

/// Extracts the 65-byte uncompressed SEC1 P-256 point (`0x04 || X(32) || Y(32)`)
/// from a 91-byte X.509 SubjectPublicKeyInfo DER public key.
///
/// Matches Module 1138 `spkiToP256Point`. Throws [FormatException] if invalid.
Uint8List spkiToP256UncompressedPoint(Uint8List spkiBytes) {
  if (spkiBytes.length != 91) {
    throw FormatException(
      'Expected 91-byte P-256 SPKI DER public key, got ${spkiBytes.length} bytes.',
    );
  }
  for (var i = 0; i < kP256SpkiPrefix.length; i++) {
    if (spkiBytes[i] != kP256SpkiPrefix[i]) {
      throw const FormatException(
        'Invalid P-256 SPKI DER header (expected secp256r1 OID).',
      );
    }
  }
  final point = Uint8List.fromList(spkiBytes.sublist(kP256SpkiPrefix.length));
  if (point.length != 65 || point[0] != 0x04) {
    throw const FormatException(
      'Invalid uncompressed P-256 EC point (expected 65 bytes starting with 0x04).',
    );
  }
  return point;
}

/// Generates a fresh Android Keystore alias in Dat Bike's `db_<uuidv4>` format.
String generateDatBikeKeyAlias([Random? random]) {
  final rng = random ?? Random.secure();
  final bytes = Uint8List(16);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  // Set RFC 4122 UUID version 4 and variant 1 bits.
  bytes[6] = (bytes[6] & 0x0F) | 0x40;
  bytes[8] = (bytes[8] & 0x3F) | 0x80;
  final hex = bytesToHex(bytes);
  return 'db_${hex.substring(0, 8)}-'
      '${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-'
      '${hex.substring(16, 20)}-'
      '${hex.substring(20, 32)}';
}

/// Encodes [bytes] as a lowercase hexadecimal string.
String bytesToHex(Uint8List bytes) {
  final buffer = StringBuffer();
  for (final byte in bytes) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Decodes a hexadecimal string (even length, optional `0x` prefix) into bytes.
Uint8List hexToBytes(String hex) {
  var cleaned = hex.trim();
  if (cleaned.startsWith('0x') || cleaned.startsWith('0X')) {
    cleaned = cleaned.substring(2);
  }
  if (cleaned.length.isOdd) {
    throw FormatException('Hex string must have even length (got ${cleaned.length}).');
  }
  final out = Uint8List(cleaned.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}
