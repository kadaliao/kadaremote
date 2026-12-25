package com.kadaliao.kadaremote.core

import org.bouncycastle.crypto.agreement.X25519Agreement
import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.PKCS5S2ParametersGenerator
import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.params.KeyParameter
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

internal val secureRandom = SecureRandom()
fun randomBytes(n: Int) = ByteArray(n).also(secureRandom::nextBytes)

/** Curve25519 comes from Bouncy Castle, since Android has it only from version 13 on. Everything else is the system's own. */
internal object Crypto {
    fun sha256(vararg parts: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run { parts.forEach(::update); digest() }

    fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key, "HmacSHA256"))
        parts.forEach(::update)
        doFinal()
    }

    /** HKDF-SHA256 for a single block of output, which is all a 32-byte key needs. */
    fun hkdf(secret: ByteArray, salt: ByteArray, info: ByteArray): ByteArray = hmac(hmac(salt, secret), info, byteArrayOf(1))

    fun pbkdf2(password: ByteArray, salt: ByteArray, rounds: Int): ByteArray {
        val generator = PKCS5S2ParametersGenerator(SHA256Digest())
        generator.init(password, salt, rounds)
        return (generator.generateDerivedMacParameters(256) as KeyParameter).key
    }

    fun verify(publicKey: ByteArray, signature: ByteArray, message: ByteArray): Boolean {
        if (publicKey.size != 32 || signature.size != 64) return false
        return Ed25519Signer().run {
            init(false, Ed25519PublicKeyParameters(publicKey, 0))
            update(message, 0, message.size)
            verifySignature(signature)
        }
    }

    /** The throwaway key of one connection. */
    class Ephemeral {
        private val key = X25519PrivateKeyParameters(secureRandom)
        val publicKey: ByteArray get() = key.generatePublicKey().encoded

        fun agree(remote: ByteArray): ByteArray {
            if (remote.size != 32) throw HandshakeException.Malformed()
            return X25519Agreement().run {
                init(key)
                ByteArray(agreementSize).also { calculateAgreement(X25519PublicKeyParameters(remote, 0), it, 0) }
            }
        }
    }
}

/** ChaCha20-Poly1305 with a counter as nonce. Not thread-safe. */
internal class Aead(key: ByteArray) {
    private val key = SecretKeySpec(key, "ChaCha20")
    private val cipher: Cipher = try {
        Cipher.getInstance("ChaCha20/Poly1305/NoPadding")  // Android
    } catch (_: GeneralSecurityException) {
        Cipher.getInstance("ChaCha20-Poly1305")  // JDK
    }

    private fun prepare(mode: Int, counter: Long): Cipher {
        val nonce = ByteArray(12)
        for (i in 0 until 8) nonce[4 + i] = (counter ushr (8 * i)).toByte()
        cipher.init(mode, key, IvParameterSpec(nonce))
        return cipher
    }

    /** Ciphertext and tag, after the first [header] bytes of [into], which are authenticated as well. */
    fun seal(counter: Long, plain: ByteArray, into: ByteArray, header: Int) {
        val c = prepare(Cipher.ENCRYPT_MODE, counter)
        if (header > 0) c.updateAAD(into, 0, header)
        c.doFinal(plain, 0, plain.size, into, header)
    }

    /** What is in [data] after its first [header] bytes. Throws when anything was changed on the way. */
    fun open(counter: Long, data: ByteArray, size: Int, header: Int): ByteArray {
        val c = prepare(Cipher.DECRYPT_MODE, counter)
        if (header > 0) c.updateAAD(data, 0, header)
        return c.doFinal(data, header, size - header)
    }
}

/** Long-term Ed25519 key of one installation. */
class DeviceIdentity(seed: ByteArray) {
    private val key = Ed25519PrivateKeyParameters(seed, 0)
    constructor() : this(randomBytes(32))

    val seed: ByteArray get() = key.encoded
    val publicKey: ByteArray = key.generatePublicKey().encoded

    internal fun sign(message: ByteArray): ByteArray = Ed25519Signer().run {
        init(true, key)
        update(message, 0, message.size)
        generateSignature()
    }

    companion object {
        /** Short, readable form of a public key. */
        fun fingerprint(publicKey: ByteArray): String = PairingCode.encode(Crypto.sha256(publicKey), 16)
    }
}

/** Eight characters without look-alikes (no 0, 1, I, O): 40 bits. */
object PairingCode {
    private const val ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
    const val LENGTH = 8

    /** Drops spaces and dashes, uppercases, and leaves out characters no code has. */
    fun normalize(input: String): String = input.uppercase().filter { it in ALPHABET }.take(LENGTH)

    fun display(code: String): String = if (code.length > 4) "${code.take(4)} ${code.drop(4)}" else code

    internal fun encode(data: ByteArray, length: Int): String {
        val out = StringBuilder()
        var acc = 0
        var bits = 0
        for (byte in data) {
            if (out.length >= length) break
            acc = ((acc shl 8) or (byte.toInt() and 0xff)) and 0xffff
            bits += 8
            while (bits >= 5 && out.length < length) {
                bits -= 5
                out.append(ALPHABET[(acc shr bits) and 31])
            }
        }
        return out.toString()
    }
}
