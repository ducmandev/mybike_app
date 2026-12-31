package vn.mybike.mybike_app

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Base64
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.math.BigInteger
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.ProviderException
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executors

/**
 * Isolated Android Keystore / Key Attestation MethodChannel bridge for the
 * Dat Bike v1.15.1 Certified Auth Lab feature.
 *
 * Uses strictly standard Android Keystore APIs (`AndroidKeyStore`, EC P-256
 * `secp256r1`, `setAttestationChallenge`, `SHA256withECDSA`, and
 * `KeyStore.getCertificateChain`). No spoofing or bypass logic.
 */
class CertifiedKeyAttestationChannel(
    private val context: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL_NAME = "vn.mybike.mybike_app/certified_key_attestation"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val CURVE_SECP256R1 = "secp256r1"
        private const val SIGNATURE_ALGORITHM = "SHA256withECDSA"
        private const val P256_COORDINATE_SIZE_BYTES = 32

        fun register(context: Context, messenger: BinaryMessenger): MethodChannel {
            val channel = MethodChannel(messenger, CHANNEL_NAME)
            channel.setMethodCallHandler(CertifiedKeyAttestationChannel(context.applicationContext))
            return channel
        }

        /**
         * Converts an ECDSA P-256 ASN.1 DER signature (`SEQUENCE { INTEGER r, INTEGER s }`)
         * into the 64-byte raw big-endian `r || s` representation.
         */
        internal fun derSignatureToRaw64(der: ByteArray): ByteArray {
            if (der.size < 8 || der[0] != 0x30.toByte()) {
                throw IllegalArgumentException("Invalid ECDSA DER signature: missing SEQUENCE tag")
            }

            var offset = 1
            val seqLenResult = readDerLength(der, offset)
            val seqLen = seqLenResult.first
            offset = seqLenResult.second
            val seqEnd = offset + seqLen
            if (seqEnd > der.size) {
                throw IllegalArgumentException("Invalid ECDSA DER signature: truncated SEQUENCE")
            }

            val rResult = readDerInteger(der, offset, seqEnd)
            val rBytes = rResult.first
            offset = rResult.second

            val sResult = readDerInteger(der, offset, seqEnd)
            val sBytes = sResult.first
            offset = sResult.second

            if (offset != seqEnd) {
                throw IllegalArgumentException("Invalid ECDSA DER signature: trailing bytes in SEQUENCE")
            }

            val raw = ByteArray(P256_COORDINATE_SIZE_BYTES * 2)
            copyUnsignedIntegerToFixed(rBytes, raw, 0, P256_COORDINATE_SIZE_BYTES)
            copyUnsignedIntegerToFixed(sBytes, raw, P256_COORDINATE_SIZE_BYTES, P256_COORDINATE_SIZE_BYTES)
            return raw
        }

        private fun readDerLength(data: ByteArray, startOffset: Int): Pair<Int, Int> {
            if (startOffset >= data.size) {
                throw IllegalArgumentException("Invalid DER length: unexpected end of input")
            }
            val first = data[startOffset].toInt() and 0xFF
            if (first < 0x80) {
                return Pair(first, startOffset + 1)
            }
            val numBytes = first and 0x7F
            if (numBytes == 0 || numBytes > 4 || startOffset + 1 + numBytes > data.size) {
                throw IllegalArgumentException("Invalid DER long-form length")
            }
            var length = 0
            for (i in 0 until numBytes) {
                length = (length shl 8) or (data[startOffset + 1 + i].toInt() and 0xFF)
            }
            return Pair(length, startOffset + 1 + numBytes)
        }

        private fun readDerInteger(data: ByteArray, startOffset: Int, limit: Int): Pair<ByteArray, Int> {
            if (startOffset >= limit || data[startOffset] != 0x02.toByte()) {
                throw IllegalArgumentException("Invalid DER signature: expected INTEGER tag")
            }
            val lenResult = readDerLength(data, startOffset + 1)
            val len = lenResult.first
            val valueStart = lenResult.second
            val valueEnd = valueStart + len
            if (len <= 0 || valueEnd > limit) {
                throw IllegalArgumentException("Invalid DER signature: truncated INTEGER")
            }
            return Pair(data.copyOfRange(valueStart, valueEnd), valueEnd)
        }

        private fun copyUnsignedIntegerToFixed(
            src: ByteArray,
            dst: ByteArray,
            dstOffset: Int,
            targetLen: Int,
        ) {
            var firstNonZero = 0
            while (firstNonZero < src.size && src[firstNonZero] == 0.toByte()) {
                firstNonZero++
            }
            val significantLen = src.size - firstNonZero
            if (significantLen > targetLen) {
                throw IllegalArgumentException(
                    "ECDSA integer component exceeds $targetLen bytes (got $significantLen)"
                )
            }
            val padOffset = dstOffset + (targetLen - significantLen)
            System.arraycopy(src, firstNonZero, dst, padOffset, significantLen)
        }

        internal fun encodeUncompressedEcPublicKeyHex(publicKey: ECPublicKey): String {
            val point = publicKey.w
            val xBytes = bigIntToFixedUnsignedBytes(point.affineX, P256_COORDINATE_SIZE_BYTES)
            val yBytes = bigIntToFixedUnsignedBytes(point.affineY, P256_COORDINATE_SIZE_BYTES)
            val uncompressed = ByteArray(1 + P256_COORDINATE_SIZE_BYTES * 2)
            uncompressed[0] = 0x04
            System.arraycopy(xBytes, 0, uncompressed, 1, P256_COORDINATE_SIZE_BYTES)
            System.arraycopy(yBytes, 0, uncompressed, 1 + P256_COORDINATE_SIZE_BYTES, P256_COORDINATE_SIZE_BYTES)
            return bytesToHex(uncompressed)
        }

        private fun bigIntToFixedUnsignedBytes(value: BigInteger, targetLen: Int): ByteArray {
            if (value.signum() < 0) {
                throw IllegalArgumentException("EC coordinate must be non-negative")
            }
            val raw = value.toByteArray()
            val out = ByteArray(targetLen)
            copyUnsignedIntegerToFixed(raw, out, 0, targetLen)
            return out
        }

        internal fun bytesToHex(bytes: ByteArray): String {
            val hexChars = CharArray(bytes.size * 2)
            val digits = "0123456789abcdef"
            for (i in bytes.indices) {
                val v = bytes[i].toInt() and 0xFF
                hexChars[i * 2] = digits[v ushr 4]
                hexChars[i * 2 + 1] = digits[v and 0x0F]
            }
            return String(hexChars)
        }

        internal fun decodeBase64Flexible(input: String): ByteArray {
            val trimmed = input.trim()
            if (trimmed.isEmpty()) return ByteArray(0)
            val isUrlSafe = trimmed.contains('-') || trimmed.contains('_')
            val flags = if (isUrlSafe) Base64.URL_SAFE else Base64.DEFAULT
            return Base64.decode(trimmed, flags)
        }
    }

    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "generateKey" -> {
                val alias = call.argument<String>("alias")?.trim()
                val challengeBase64 = call.argument<String>("challengeBase64")
                if (alias.isNullOrEmpty()) {
                    result.error("INVALID_ARGUMENT", "alias must be a non-empty string", null)
                    return
                }
                runAsync(result) {
                    generateKey(alias, challengeBase64)
                }
            }
            "getKeyInfo" -> {
                val alias = call.argument<String>("alias")?.trim()
                if (alias.isNullOrEmpty()) {
                    result.error("INVALID_ARGUMENT", "alias must be a non-empty string", null)
                    return
                }
                runAsync(result) {
                    getKeyInfo(alias)
                }
            }
            "signPayload" -> {
                val alias = call.argument<String>("alias")?.trim()
                val payloadBase64 = call.argument<String>("payloadBase64")
                if (alias.isNullOrEmpty()) {
                    result.error("INVALID_ARGUMENT", "alias must be a non-empty string", null)
                    return
                }
                if (payloadBase64 == null) {
                    result.error("INVALID_ARGUMENT", "payloadBase64 is required", null)
                    return
                }
                runAsync(result) {
                    signPayload(alias, payloadBase64)
                }
            }
            "deleteKey" -> {
                val alias = call.argument<String>("alias")?.trim()
                if (alias.isNullOrEmpty()) {
                    result.error("INVALID_ARGUMENT", "alias must be a non-empty string", null)
                    return
                }
                runAsync(result) {
                    deleteKey(alias)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun runAsync(result: MethodChannel.Result, block: () -> Any?) {
        executor.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (e: ChannelErrorException) {
                mainHandler.post { result.error(e.code, e.message, e.details) }
            } catch (e: IllegalArgumentException) {
                mainHandler.post { result.error("INVALID_ARGUMENT", e.message, null) }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error(
                        "KEYSTORE_ERROR",
                        e.message ?: e.javaClass.simpleName,
                        e.javaClass.name,
                    )
                }
            }
        }
    }

    private fun loadKeyStore(): KeyStore {
        return KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
    }

    private fun hasStrongBoxFeature(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
    }

    private fun generateKey(alias: String, challengeBase64: String?): Map<String, Any?> {
        val challengeBytes = if (!challengeBase64.isNullOrBlank()) {
            try {
                decodeBase64Flexible(challengeBase64)
            } catch (e: IllegalArgumentException) {
                throw ChannelErrorException("INVALID_ARGUMENT", "Invalid challengeBase64: ${e.message}")
            }
        } else {
            null
        }

        val keyStore = loadKeyStore()
        if (keyStore.containsAlias(alias)) {
            keyStore.deleteEntry(alias)
        }

        var usedStrongBox = false
        val keyPair = try {
            if (hasStrongBoxFeature()) {
                try {
                    val generated = generateEcP256KeyPair(
                        alias = alias,
                        challengeBytes = challengeBytes,
                        useStrongBox = true,
                    )
                    usedStrongBox = true
                    generated
                } catch (e: Exception) {
                    // Graceful fallback from StrongBox to TEE / default AndroidKeyStore.
                    if (isStrongBoxFallbackException(e)) {
                        generateEcP256KeyPair(
                            alias = alias,
                            challengeBytes = challengeBytes,
                            useStrongBox = false,
                        )
                    } else {
                        throw e
                    }
                }
            } else {
                generateEcP256KeyPair(
                    alias = alias,
                    challengeBytes = challengeBytes,
                    useStrongBox = false,
                )
            }
        } catch (e: Exception) {
            throw ChannelErrorException(
                "KEY_GENERATION_FAILED",
                "Failed to generate AndroidKeyStore P-256 key '$alias': ${e.message ?: e.javaClass.simpleName}",
                e.javaClass.name,
            )
        }

        val ecPublicKey = keyPair.public as? ECPublicKey
            ?: throw ChannelErrorException("KEY_GENERATION_FAILED", "Generated key is not an ECPublicKey")

        val refreshedKeyStore = loadKeyStore()
        val certChain = refreshedKeyStore.getCertificateChain(alias)
            ?.map { Base64.encodeToString(it.encoded, Base64.NO_WRAP) }
            ?: emptyList()

        val securityLevel = resolveSecurityLevel(keyPair.private, usedStrongBox)

        return mapOf(
            "alias" to alias,
            "publicKeySpkiBase64" to Base64.encodeToString(ecPublicKey.encoded, Base64.NO_WRAP),
            "publicKeyUncompressedHex" to encodeUncompressedEcPublicKeyHex(ecPublicKey),
            "certChainBase64" to certChain,
            "securityLevel" to securityLevel,
            "created" to true,
        )
    }

    private fun isStrongBoxFallbackException(e: Exception): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && e is StrongBoxUnavailableException) {
            return true
        }
        return e is ProviderException || e is GeneralSecurityException
    }

    private fun generateEcP256KeyPair(
        alias: String,
        challengeBytes: ByteArray?,
        useStrongBox: Boolean,
    ): java.security.KeyPair {
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, ANDROID_KEYSTORE)
        val builder = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY,
        )
            .setAlgorithmParameterSpec(ECGenParameterSpec(CURVE_SECP256R1))
            .setDigests(KeyProperties.DIGEST_SHA256)

        if (challengeBytes != null && challengeBytes.isNotEmpty()) {
            builder.setAttestationChallenge(challengeBytes)
        }
        if (useStrongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            builder.setIsStrongBoxBacked(true)
        }

        generator.initialize(builder.build())
        return generator.generateKeyPair()
    }

    private fun getKeyInfo(alias: String): Map<String, Any?> {
        val keyStore = loadKeyStore()
        if (!keyStore.containsAlias(alias)) {
            return mapOf(
                "exists" to false,
                "alias" to alias,
                "publicKeySpkiBase64" to null,
                "publicKeyUncompressedHex" to null,
                "certChainBase64" to emptyList<String>(),
                "securityLevel" to "NONE",
            )
        }

        val entry = keyStore.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
            ?: return mapOf(
                "exists" to false,
                "alias" to alias,
                "publicKeySpkiBase64" to null,
                "publicKeyUncompressedHex" to null,
                "certChainBase64" to emptyList<String>(),
                "securityLevel" to "NONE",
            )

        val cert = entry.certificate
        val ecPublicKey = cert?.publicKey as? ECPublicKey
            ?: throw ChannelErrorException("KEYSTORE_ERROR", "Stored key '$alias' is not an EC key")

        val certChain = (keyStore.getCertificateChain(alias) ?: entry.certificateChain)
            ?.map { Base64.encodeToString(it.encoded, Base64.NO_WRAP) }
            ?: emptyList()

        val securityLevel = resolveSecurityLevel(entry.privateKey, fallbackStrongBox = false)

        return mapOf(
            "exists" to true,
            "alias" to alias,
            "publicKeySpkiBase64" to Base64.encodeToString(ecPublicKey.encoded, Base64.NO_WRAP),
            "publicKeyUncompressedHex" to encodeUncompressedEcPublicKeyHex(ecPublicKey),
            "certChainBase64" to certChain,
            "securityLevel" to securityLevel,
        )
    }

    private fun signPayload(alias: String, payloadBase64: String): Map<String, Any> {
        val payloadBytes = try {
            decodeBase64Flexible(payloadBase64)
        } catch (e: IllegalArgumentException) {
            throw ChannelErrorException("INVALID_ARGUMENT", "Invalid payloadBase64: ${e.message}")
        }

        val keyStore = loadKeyStore()
        if (!keyStore.containsAlias(alias)) {
            throw ChannelErrorException("KEY_NOT_FOUND", "Key alias '$alias' does not exist in AndroidKeyStore")
        }

        val entry = keyStore.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
            ?: throw ChannelErrorException("KEY_NOT_FOUND", "Private key entry '$alias' not found")

        val derBytes = try {
            val signer = Signature.getInstance(SIGNATURE_ALGORITHM)
            signer.initSign(entry.privateKey)
            signer.update(payloadBytes)
            signer.sign()
        } catch (e: Exception) {
            throw ChannelErrorException(
                "SIGN_FAILED",
                "ECDSA P-256 signing failed for '$alias': ${e.message ?: e.javaClass.simpleName}",
                e.javaClass.name,
            )
        }

        val raw64 = try {
            derSignatureToRaw64(derBytes)
        } catch (e: IllegalArgumentException) {
            throw ChannelErrorException("INVALID_SIGNATURE", "Failed to convert DER signature to raw 64B: ${e.message}")
        }

        return mapOf(
            "derSignatureBase64" to Base64.encodeToString(derBytes, Base64.NO_WRAP),
            "rawSignature64Base64" to Base64.encodeToString(raw64, Base64.NO_WRAP),
            "rawSignature64Hex" to bytesToHex(raw64),
        )
    }

    private fun deleteKey(alias: String): Map<String, Any> {
        val keyStore = loadKeyStore()
        val existed = keyStore.containsAlias(alias)
        if (existed) {
            keyStore.deleteEntry(alias)
        }
        return mapOf("deleted" to existed)
    }

    private fun resolveSecurityLevel(privateKey: PrivateKey, fallbackStrongBox: Boolean): String {
        return try {
            val factory = KeyFactory.getInstance(privateKey.algorithm, ANDROID_KEYSTORE)
            val keyInfo = factory.getKeySpec(privateKey, KeyInfo::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                when (keyInfo.securityLevel) {
                    KeyProperties.SECURITY_LEVEL_STRONGBOX -> "STRONGBOX"
                    KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> "TEE"
                    KeyProperties.SECURITY_LEVEL_SOFTWARE -> "SOFTWARE"
                    KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE -> "UNKNOWN_SECURE"
                    else -> if (fallbackStrongBox) "STRONGBOX" else "UNKNOWN"
                }
            } else {
                @Suppress("DEPRECATION")
                when {
                    fallbackStrongBox -> "STRONGBOX"
                    keyInfo.isInsideSecureHardware -> "TEE"
                    else -> "SOFTWARE"
                }
            }
        } catch (_: Exception) {
            if (fallbackStrongBox) "STRONGBOX" else "UNKNOWN"
        }
    }

    private class ChannelErrorException(
        val code: String,
        override val message: String,
        val details: Any? = null,
    ) : Exception(message)
}
