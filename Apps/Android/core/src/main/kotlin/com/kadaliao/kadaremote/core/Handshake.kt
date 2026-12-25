package com.kadaliao.kadaremote.core

import kotlinx.serialization.Serializable
import java.io.IOException
import java.security.GeneralSecurityException

sealed class HandshakeException(message: String) : Exception(message) {
    class Version(val host: Int) : HandshakeException("host speaks version $host")
    class BadSignature : HandshakeException("bad signature")
    /** The host's key is not the one saved for it. */
    class IdentityChanged : HandshakeException("identity changed")
    class Denied(val why: String) : HandshakeException(why)
    class Malformed : HandshakeException("malformed")
    /** The host asked for a code and there was none. */
    class NoCode : HandshakeException("no pairing code")
}

@Serializable
internal class Hello(val v: Int, @Serializable(with = Base64Bytes::class) val e: ByteArray, @Serializable(with = Base64Bytes::class) val n: ByteArray)

@Serializable
internal class AuthMessage(
    @Serializable(with = Base64Bytes::class) val key: ByteArray,
    @Serializable(with = Base64Bytes::class) val sig: ByteArray,
    val peer: PeerDescription,
    val purpose: LinkPurpose? = null,
    /** Set by a viewer that cannot otherwise tell the host is genuine. */
    val insistOnCode: Boolean? = null,
)

@Serializable
internal class AuthVerdict(
    val status: Status,
    val message: String? = null,
    val attemptsLeft: Int? = null,
    /** Host's proof that it knows the pairing code too. */
    @Serializable(with = Base64Bytes::class) val proof: ByteArray? = null,
) {
    @Serializable
    enum class Status { ok, codeRequired, wrongCode, denied }
}

@Serializable
internal class CodeProof(@Serializable(with = Base64Bytes::class) val proof: ByteArray)

/**
 * Keys both sides derive from the ephemeral exchange. Everything after the two
 * hellos is encrypted with them, and both identities sign [transcript].
 */
class SessionKeys internal constructor(shared: ByteArray, clientHello: ByteArray, serverHello: ByteArray) {
    private val transcript = Crypto.sha256(
        "kada-remote-1".encodeToByteArray(), length(clientHello), clientHello, length(serverHello), serverHello)

    internal val controlC2H = derive(shared, "control c2h")
    internal val controlH2C = derive(shared, "control h2c")
    internal val mediaC2H = derive(shared, "media c2h")
    internal val mediaH2C = derive(shared, "media h2c")

    private fun length(part: ByteArray) = ByteWriter(4).run { u32(part.size); toByteArray() }
    private fun derive(shared: ByteArray, label: String) = Crypto.hkdf(shared, transcript, label.encodeToByteArray())

    internal fun hostPayload() = "kada host".encodeToByteArray() + transcript
    internal fun clientPayload(host: ByteArray) = "kada client".encodeToByteArray() + transcript + host

    /** Stretched so that a recorded proof cannot be brute-forced while the code is valid. */
    internal fun codeKey(code: String) = Crypto.pbkdf2(code.encodeToByteArray(), transcript, 200_000)

    internal fun proof(key: ByteArray, role: String, host: ByteArray, client: ByteArray) =
        Crypto.hmac(key, role.encodeToByteArray(), transcript, host, client)
}

/** One direction of the ordered control channel: the nonce is a counter. */
internal class StreamCipher(key: ByteArray) {
    private val aead = Aead(key)
    private var counter = 0L

    fun seal(plain: ByteArray): ByteArray = ByteArray(plain.size + 16).also { aead.seal(counter++, plain, it, 0) }

    fun open(data: ByteArray): ByteArray {
        if (data.size < 16) throw HandshakeException.Malformed()
        try { return aead.open(counter++, data, data.size, 0) } catch (e: GeneralSecurityException) { throw IOException(e) }
    }
}

enum class DatagramType(val code: Int) {
    // Viewer to host.
    Input(0x02), Feedback(0x03), Ping(0x04), Nack(0x05),
    // Host to viewer.
    Video(0x11), Audio(0x12), Cursor(0x13), InputAck(0x14), Pong(0x15), VideoTail(0x16);

    companion object { fun of(code: Int) = entries.firstOrNull { it.code == code } }
}

/**
 * Media datagrams: type, connection id, packet number in the clear (but
 * authenticated), then ciphertext and tag. Rejects replays. Used by one thread.
 */
internal class DatagramCipher(private val connectionID: Int, sendKey: ByteArray, receiveKey: ByteArray) {
    class Opened(val type: DatagramType, val number: Long, val payload: ByteArray)

    private val sealer = Aead(sendKey)
    private val opener = Aead(receiveKey)
    private var nextPacket = 1L
    private var highest = 0L
    /** Bit i of word w: packet `(some multiple of 2048) + 64w + i` was seen. Holds the word of [highest] and the 31 before it. */
    private val window = LongArray(32)

    fun seal(type: DatagramType, payload: ByteArray): ByteArray {
        val number = nextPacket++
        val out = ByteArray(OVERHEAD + payload.size)
        ByteWriter(HEADER).apply { u8(type.code); u32(connectionID); u64(number) }.toByteArray().copyInto(out)
        sealer.seal(number, payload, out, HEADER)
        return out
    }

    /** Null for anything that is not an authentic, new packet of this connection. */
    fun open(datagram: ByteArray, size: Int = datagram.size): Opened? {
        if (size < OVERHEAD) return null
        val r = ByteReader(datagram, 0, size)
        val type = DatagramType.of(r.u8()) ?: return null
        if (r.u32() != connectionID) return null
        val number = r.u64()
        if (seen(number)) return null
        val payload = try { opener.open(number, datagram, size, HEADER) } catch (_: GeneralSecurityException) { return null }
        // Marked only once authenticated, so forged numbers cannot move the window.
        mark(number)
        return Opened(type, number, payload)
    }

    private fun word(n: Long) = ((n ushr 6) % window.size).toInt()

    private fun seen(n: Long): Boolean {
        if (n <= 0) return true
        if (n > highest) return false
        if ((highest ushr 6) - (n ushr 6) >= window.size) return true
        return window[word(n)] and (1L shl (n and 63).toInt()) != 0L
    }

    private fun mark(n: Long) {
        if (n > highest) {
            val from = highest ushr 6
            val to = n ushr 6
            for (w in from + 1..minOf(to, from + window.size)) window[(w % window.size).toInt()] = 0
            highest = n
        }
        window[word(n)] = window[word(n)] or (1L shl (n and 63).toInt())
    }

    companion object {
        const val HEADER = 13
        const val OVERHEAD = HEADER + 16
    }
}
