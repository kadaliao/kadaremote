package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.io.IOException
import kotlin.math.min

/**
 * A shell on a computer, over a connection of its own: neither the desktop nor its
 * permissions are needed. The shell stays on the computer when this goes away, and
 * [start] finds it again. Belongs to the thread of [scope].
 */
class RemoteTerminal(
    private val deviceID: String, private val store: DeviceStore, private val identity: DeviceIdentity, private val me: PeerDescription,
    private val scope: CoroutineScope,
) {
    sealed interface State {
        data object Connecting : State
        /** The computer wants its login password, see [unlock]. Says what was wrong with the last one. */
        data class Locked(val why: String?) : State
        data object Open : State
        /** The connection broke and is being made again. */
        data object Interrupted : State
        /** The shell is gone. */
        data class Ended(val why: String) : State
        data class Failed(val why: String) : State
    }

    private val _state = MutableStateFlow<State>(State.Connecting)
    val state: StateFlow<State> = _state.asStateFlow()

    /** Bytes to show. `old` ones are from before this connection: questions in them must not be answered again. */
    var onOutput: ((data: ByteArray, old: Boolean) -> Unit)? = null
    /** Start with an empty screen. */
    var onReset: (() -> Unit)? = null

    private var link: ControlLink? = null
    private var loop: Job? = null
    private var size = 80 to 24
    /** The size the computer was told when opening. */
    private var asked = size
    private var shell: String? = null
    /** Kept only until the computer has answered. */
    private var password: String? = null
    /** Gets back to the same shell after an interruption. Gone with this object. */
    private var pass: String? = null
    /** How much of the shell's output has arrived, and what of that the computer knows about. */
    private var position = 0L
    private var acknowledged = 0L
    private var oldUntil = 0L
    private var hasShown = false
    private var lastEcho = 0L
    /** Nobody can see the app. */
    private val paused = MutableStateFlow(false)

    // MARK: Use

    /** Connects, and once the password is right opens a new shell if this device has none there. */
    fun start(columns: Int, rows: Int) {
        size = columns to rows
        if (loop?.isActive == true) return
        _state.value = State.Connecting
        run()
    }

    fun restart() {
        close()
        _state.value = State.Connecting
        run()
    }

    fun unlock(password: String) {
        if (state.value !is State.Locked) return
        this.password = password
        _state.value = State.Connecting
        // Without a connection it goes out with the next one.
        link?.let(::open)
    }

    fun send(data: ByteArray) {
        if (state.value == State.Open && data.isNotEmpty()) link?.send(ControlMessage.TerminalInput, data)
    }

    fun resize(columns: Int, rows: Int) {
        if (columns to rows == size) return
        size = columns to rows
        if (state.value == State.Open) link?.send(ControlMessage.TerminalResize(columns, rows))
    }

    /** Call when the app can no longer be seen: nothing connects any more. The shell goes on. */
    fun pause() { paused.value = true }

    /** Call when the app is back: a connection that slept is usually dead. */
    fun resume() {
        paused.value = false
        if (loop?.isActive != true || state.value == State.Open && MonoClock.micros() - lastEcho <= 4_000_000) return
        if (state.value == State.Open) _state.value = State.Interrupted
        close()
        run()
    }

    /** Ends the shell and everything in it. */
    fun end() { link?.send(ControlMessage.TerminalEnd) }

    /** Only leaves; the shell goes on. */
    fun close() {
        loop?.cancel()
        loop = null
        link?.close()
        link = null
    }

    // MARK: Connection

    private fun run() { loop = scope.launch { keepConnected() } }

    private suspend fun keepConnected() {
        var failures = 0
        while (true) {
            paused.first { !it }
            val device = store.device(deviceID) ?: return
            try {
                val key = device.keyBytes ?: throw IOException("not paired")
                val hit = Prober.firstReachable(device.addresses, device.port) ?: throw IOException("unreachable")
                val link = ControlLink.connect(hit.socket, identity, me, LinkPurpose.terminal, expectedKey = key) { null }
                this.link = link
                failures = 0
                if (serve(link)) return
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                when (e) {
                    is HandshakeException.IdentityChanged -> return stop(State.Failed("这台电脑的身份和上次不一样，连接已中止。"))
                    is HandshakeException.Denied -> return stop(State.Failed(e.why.ifEmpty { "电脑拒绝了连接" }))
                    is HandshakeException.NoCode -> return stop(State.Failed("这台电脑不再认得这台设备，请回到设备页重新配对。"))
                    else -> {}
                }
            }
            link?.close()
            link = null
            if (state.value == State.Open) _state.value = State.Interrupted
            failures++
            if (state.value == State.Connecting && failures >= 3) return stop(State.Failed("连不上这台电脑。请确认它开着、没有睡眠，并且 KadaRemote 正在运行。"))
            delay(min(3000L, 300L * failures))
        }
    }

    private fun stop(final: State) {
        _state.value = final
        link?.close()
        link = null
        loop = null
    }

    private fun open(link: ControlLink) {
        asked = size
        link.send(ControlMessage.TerminalOpen(TerminalRequest(shell, position, size.first, size.second, password, pass)))
    }

    /** True once there is nothing left to connect to. */
    private suspend fun serve(link: ControlLink): Boolean = coroutineScope {
        lastEcho = MonoClock.micros()
        open(link)
        val heartbeat = launch {
            var n = 0
            while (true) {
                delay(2_000)
                link.send(ControlMessage.Ping(++n))
                // TCP alone can take a minute to notice that the network is gone.
                if (MonoClock.micros() - lastEcho > 9_000_000) link.close()
            }
        }
        // A short look at another app keeps the connection, a long one would only cost battery.
        val patience = launch {
            paused.collectLatest { if (it) { delay(60_000); link.close() } }
        }
        try {
            for (item in link.messages) {
                lastEcho = MonoClock.micros()
                when (val message = item.message) {
                    is ControlMessage.TerminalLocked -> {
                        // Connecting anew while the user is typing: what was wrong still stands.
                        if (state.value is State.Locked && message.why == null) continue
                        password = null
                        pass = null
                        _state.value = State.Locked(message.why)
                    }
                    is ControlMessage.TerminalIsOpen -> opened(message.opened, link)
                    ControlMessage.TerminalOutput -> show(item.attachment, link)
                    is ControlMessage.TerminalIsClosed -> {
                        // The next one starts from nothing.
                        shell = null
                        position = 0
                        password = null
                        pass = null
                        stop(if (message.closed.kind == TerminalClosed.Kind.exited) State.Ended(message.closed.message) else State.Failed(message.closed.message))
                        return@coroutineScope true
                    }
                    else -> {}
                }
            }
            false
        } finally {
            heartbeat.cancel()
            patience.cancel()
        }
    }

    private fun opened(opened: TerminalOpened, link: ControlLink) {
        password = null
        pass = opened.pass
        if (opened.id != shell || opened.position != position) {
            // Nothing to clear the first time.
            if (hasShown) onReset?.invoke()
            hasShown = false
            shell = opened.id
            position = opened.position
        }
        acknowledged = position
        oldUntil = opened.end
        _state.value = State.Open
        if (size != asked) link.send(ControlMessage.TerminalResize(size.first, size.second))
    }

    private fun show(data: ByteArray, link: ControlLink) {
        hasShown = true
        val old = (oldUntil - position).coerceIn(0, data.size.toLong()).toInt()
        if (old > 0) onOutput?.invoke(data.copyOf(old), true)
        if (old < data.size) onOutput?.invoke(data.copyOfRange(old, data.size), false)
        position += data.size
        if (position - acknowledged < ACKNOWLEDGE_EVERY) return
        acknowledged = position
        link.send(ControlMessage.TerminalSeen(position))
    }

    private companion object { const val ACKNOWLEDGE_EVERY = 32 shl 10 }
}
