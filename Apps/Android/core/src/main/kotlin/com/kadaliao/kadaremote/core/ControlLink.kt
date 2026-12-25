package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import kotlin.coroutines.ContinuationInterceptor

/** 100.64.0.0/10 or fd7a:115c:a1e0::/48. */
val InetAddress.isTailnet: Boolean
    get() {
        val b = address.map { it.toInt() and 0xff }
        return if (b.size == 4) b[0] == 100 && b[1] and 0xc0 == 64 else b.take(6) == listOf(0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0)
    }

/** Authenticated, encrypted, ordered message channel over TCP. */
class ControlLink private constructor(
    private val transport: FramedSocket, val keys: SessionKeys, private val sealer: StreamCipher, private val opener: StreamCipher,
    val peerKey: ByteArray, val peer: PeerDescription,
) {
    class Incoming(val message: ControlMessage, val attachment: ByteArray)
    private class Outgoing(val message: ControlMessage, val attachment: ByteArray, val done: CompletableDeferred<Unit>?)

    val remote: InetSocketAddress = transport.remote
    /** Ends when the connection does, with the reason if there was one. Holds the host back when nobody reads. */
    val messages: ReceiveChannel<Incoming> get() = incoming

    private val incoming = Channel<Incoming>(16)
    private val outgoing = Channel<Outgoing>(Channel.UNLIMITED, onUndeliveredElement = { it.done?.completeExceptionally(IOException("closed")) })
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    init {
        scope.launch {
            try {
                while (true) ControlCodec.decode(opener.open(transport.receive(MAX_FRAME)))?.let { incoming.send(Incoming(it.first, it.second)) }
            } catch (e: Exception) { end(e) }
        }
        scope.launch {
            for (item in outgoing) {
                try {
                    // Sealed here, since the order of sealing is the order on the wire.
                    transport.send(sealer.seal(ControlCodec.encode(item.message, item.attachment)))
                    item.done?.complete(Unit)
                } catch (e: Exception) {
                    item.done?.completeExceptionally(e)
                    return@launch end(e)
                }
            }
        }
    }

    private fun end(cause: Exception?) {
        incoming.close(cause)
        outgoing.close()
        while (true) (outgoing.tryReceive().getOrNull() ?: break).done?.completeExceptionally(IOException("closed"))
        transport.close()
        scope.cancel()
    }

    fun close() = end(null)

    /** Queues a message. Order is the call order; errors end [messages]. */
    fun send(message: ControlMessage, attachment: ByteArray = ControlCodec.EMPTY) { outgoing.trySend(Outgoing(message, attachment, null)) }

    /** Sends and waits until the network stack took the data, so bulk senders don't pile up memory. */
    suspend fun sendAndWait(message: ControlMessage, attachment: ByteArray = ControlCodec.EMPTY) {
        val done = CompletableDeferred<Unit>()
        if (!outgoing.trySend(Outgoing(message, attachment, done)).isSuccess) throw IOException("closed")
        done.await()
    }

    companion object {
        private const val MAX_FRAME = 32 shl 20
        private const val STEP_TIMEOUT = 8_000

        /**
         * Shakes hands over a [socket] that is already connected, and closes it if that fails.
         *
         * [expectedKey] is the host key saved when pairing, [expectedFingerprint] comes from a QR code.
         * [code] is asked for the pairing code (with the attempts left after a wrong one) in the caller's
         * own context; null gives up.
         */
        suspend fun connect(
            socket: Socket, identity: DeviceIdentity, me: PeerDescription, purpose: LinkPurpose = LinkPurpose.control,
            expectedKey: ByteArray? = null, expectedFingerprint: String? = null, code: suspend (attemptsLeft: Int?) -> String?,
        ): ControlLink {
            val transport = FramedSocket(socket)
            val caller = currentCoroutineContext()[ContinuationInterceptor] ?: Dispatchers.Default
            var link: ControlLink? = null
            try {
                return coroutineScope {
                    // Reading from a socket cannot be cancelled, only cut off.
                    val guard = launch(Dispatchers.IO, CoroutineStart.UNDISPATCHED) { try { awaitCancellation() } finally { if (link == null) transport.close() } }
                    withContext(Dispatchers.IO) {
                        link = handshake(transport, identity, me, purpose, expectedKey, expectedFingerprint) { left -> withContext(caller) { code(left) } }
                    }
                    guard.cancel()
                    link!!
                }
            } catch (e: Throwable) {
                link?.close() ?: transport.close()
                throw e
            }
        }

        private suspend fun handshake(
            transport: FramedSocket, identity: DeviceIdentity, me: PeerDescription, purpose: LinkPurpose,
            expectedKey: ByteArray?, expectedFingerprint: String?, code: suspend (Int?) -> String?,
        ): ControlLink {
            fun <T> pack(kind: KSerializer<T>, value: T) = wireJson.encodeToString(kind, value).encodeToByteArray()
            fun <T> unpack(kind: KSerializer<T>, data: ByteArray) =
                try { wireJson.decodeFromString(kind, data.decodeToString()) } catch (_: IllegalArgumentException) { throw HandshakeException.Malformed() }

            transport.timeout = STEP_TIMEOUT
            val ephemeral = Crypto.Ephemeral()
            val clientHello = pack(Hello.serializer(), Hello(Wire.VERSION, ephemeral.publicKey, randomBytes(16)))
            transport.send(clientHello)
            val serverHello = transport.receive(4096)
            val hello = unpack(Hello.serializer(), serverHello)
            if (hello.v != Wire.VERSION) throw HandshakeException.Version(hello.v)
            val keys = SessionKeys(ephemeral.agree(hello.e), clientHello, serverHello)
            val sealer = StreamCipher(keys.controlC2H)
            val opener = StreamCipher(keys.controlH2C)

            val host = unpack(AuthMessage.serializer(), opener.open(transport.receive(4096)))
            if (!Crypto.verify(host.key, host.sig, keys.hostPayload())) throw HandshakeException.BadSignature()
            if (expectedKey != null && !expectedKey.contentEquals(host.key)) throw HandshakeException.IdentityChanged()
            if (expectedFingerprint != null && expectedFingerprint != DeviceIdentity.fingerprint(host.key)) throw HandshakeException.IdentityChanged()

            // A first contact outside the tailnet has nothing vouching for the host, so insist on the code.
            val address = transport.remote.address
            val insist = expectedKey == null && !address.isTailnet && !address.isLoopbackAddress
            val mine = AuthMessage(identity.publicKey, identity.sign(keys.clientPayload(host.key)), me, purpose, insist)
            transport.send(sealer.seal(pack(AuthMessage.serializer(), mine)))

            var proofKey: ByteArray? = null
            while (true) {
                val verdict = unpack(AuthVerdict.serializer(), opener.open(transport.receive(4096)))
                when (verdict.status) {
                    AuthVerdict.Status.ok -> {
                        val key = proofKey
                        if (key != null) {
                            val expected = keys.proof(key, "host", host.key, identity.publicKey)
                            if (verdict.proof?.contentEquals(expected) != true) throw HandshakeException.BadSignature()
                        } else if (insist) throw HandshakeException.BadSignature()
                        transport.timeout = 0
                        return ControlLink(transport, keys, sealer, opener, host.key, host.peer)
                    }
                    AuthVerdict.Status.denied -> throw HandshakeException.Denied(verdict.message ?: "")
                    AuthVerdict.Status.codeRequired, AuthVerdict.Status.wrongCode -> {
                        val left = if (verdict.status == AuthVerdict.Status.wrongCode) verdict.attemptsLeft ?: 0 else null
                        val entered = code(left) ?: throw HandshakeException.NoCode()
                        val key = keys.codeKey(PairingCode.normalize(entered))
                        proofKey = key
                        val proof = CodeProof(keys.proof(key, "client", host.key, identity.publicKey))
                        transport.send(sealer.seal(pack(CodeProof.serializer(), proof)))
                    }
                }
            }
        }
    }
}

/** Length-prefixed frames on a TCP connection. Calls block. */
internal class FramedSocket(private val socket: Socket) {
    val remote = socket.remoteSocketAddress as InetSocketAddress
    private val input = DataInputStream(BufferedInputStream(socket.getInputStream(), 64 shl 10))
    private val output = socket.getOutputStream()

    init {
        socket.tcpNoDelay = true
        socket.keepAlive = true
    }

    /** Milliseconds a read may take; 0 waits forever. */
    var timeout: Int
        get() = socket.soTimeout
        set(value) { socket.soTimeout = value }

    fun send(frame: ByteArray) {
        // In one piece, or the length would travel in a packet of its own.
        output.write(ByteWriter(frame.size + 4).run { u32(frame.size); bytes(frame); toByteArray() })
    }

    fun receive(limit: Int): ByteArray {
        val size = Integer.reverseBytes(input.readInt())
        if (size !in 1..limit) throw HandshakeException.Malformed()
        return ByteArray(size).also(input::readFully)
    }

    fun close() { try { socket.close() } catch (_: IOException) {} }
}
