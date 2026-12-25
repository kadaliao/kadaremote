package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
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
import java.net.InetSocketAddress
import java.util.Base64
import kotlin.math.min

/**
 * One computer as the viewer sees it: a control connection that comes up when its page
 * opens, and a stream on top of it while the desktop is shown.
 *
 * Belongs to the thread of [scope], the main thread in the app.
 */
class RemoteSession(
    device: SavedDevice, private val store: DeviceStore, private val identity: DeviceIdentity, private val me: PeerDescription,
    private val scope: CoroutineScope, private val video: VideoOutput, private val audio: AudioOutput,
    /** Came with a QR code, used once. */
    private var presetCode: String? = null,
) {
    sealed interface Link {
        data object Idle : Link
        data object Connecting : Link
        /** Waiting for the pairing code; [attemptsLeft] is set after a wrong one. */
        data class NeedsCode(val attemptsLeft: Int?) : Link
        data object Connected : Link
        data class Failed(val why: String) : Link
    }

    enum class Stream { Off, Starting, Live, Interrupted }

    class Cursor(val shape: CursorShape, val png: ByteArray)

    val deviceID = device.id
    private val _link = MutableStateFlow<Link>(Link.Idle)
    private val _stream = MutableStateFlow(Stream.Off)
    private val _info = MutableStateFlow<HostInfo?>(null)
    private val _apps = MutableStateFlow<List<AppInfo>>(emptyList())
    private val _thumbnail = MutableStateFlow(0)
    private val _displays = MutableStateFlow<List<DisplayInfo>>(emptyList())
    private val _currentDisplay = MutableStateFlow(0L)
    private val _videoSize = MutableStateFlow(Size.ZERO)
    private val _stats = MutableStateFlow(SessionStats())
    private val _route = MutableStateFlow<Route?>(null)
    private val _screenLocked = MutableStateFlow(false)
    private val _shielded = MutableStateFlow(false)
    private val _viewOnly = MutableStateFlow(false)
    private val _preferences = MutableStateFlow(device.preferences)

    val link: StateFlow<Link> = _link.asStateFlow()
    val stream: StateFlow<Stream> = _stream.asStateFlow()
    val info: StateFlow<HostInfo?> = _info.asStateFlow()
    val apps: StateFlow<List<AppInfo>> = _apps.asStateFlow()
    /** Goes up whenever the store has a new thumbnail of this computer. */
    val thumbnail: StateFlow<Int> = _thumbnail.asStateFlow()
    val displays: StateFlow<List<DisplayInfo>> = _displays.asStateFlow()
    val currentDisplay: StateFlow<Long> = _currentDisplay.asStateFlow()
    val videoSize: StateFlow<Size> = _videoSize.asStateFlow()
    val stats: StateFlow<SessionStats> = _stats.asStateFlow()
    /** Null until the computer has told. */
    val route: StateFlow<Route?> = _route.asStateFlow()
    val screenLocked: StateFlow<Boolean> = _screenLocked.asStateFlow()
    /** The computer has blacked out its own displays. */
    val shielded: StateFlow<Boolean> = _shielded.asStateFlow()
    val viewOnly: StateFlow<Boolean> = _viewOnly.asStateFlow()
    val preferences: StateFlow<DevicePreferences> = _preferences.asStateFlow()
    /** Problems worth a short banner; cleared by the view. */
    val notice = MutableStateFlow<String?>(null)

    // Read once per frame, so plain values will do.
    var cursorPosition = UnitPoint(0.5, 0.5)
        private set
    var cursorVisible = true
        private set
    var cursor: Cursor? = null
        private set

    /** Text or image that was just copied on the computer. */
    var onClipboard: ((ClipboardKind, ByteArray) -> Unit)? = null
    var onTextFocus: ((Boolean) -> Unit)? = null
    var onSlideGrabbed: (() -> Unit)? = null

    private var control: ControlLink? = null
    private var media: MediaReceiver? = null
    private var loop: Job? = null
    private var codeRequest: CompletableDeferred<String?>? = null
    private var wantsStream = false
    /** Nobody can see the app. */
    private val paused = MutableStateFlow(false)
    private var selection: DisplaySelection = DisplaySelection.Main
    private var lastLocalMove = 0L
    private var lastEcho = 0L

    // MARK: Connection

    /** Brings up the control connection and keeps it up until [close]. */
    fun open() {
        if (loop?.isActive == true) return
        _link.value = Link.Connecting
        loop = scope.launch { run() }
    }

    fun close() {
        leaveDesktop()
        hangUp()
        cancelCode()
        _link.value = Link.Idle
    }

    fun retry() {
        hangUp()
        open()
    }

    private fun hangUp() {
        loop?.cancel()
        loop = null
        control?.close()
        control = null
    }

    fun submit(code: String) {
        val request = codeRequest ?: return
        codeRequest = null
        _link.value = Link.Connecting
        request.complete(code)
    }

    fun cancelCode() {
        codeRequest?.complete(null)
        codeRequest = null
    }

    private suspend fun run() {
        var failures = 0
        while (true) {
            paused.first { !it }
            val device = store.device(deviceID) ?: return
            try {
                val hit = Prober.firstReachable(device.addresses, device.port) ?: throw IOException("unreachable")
                val control = ControlLink.connect(
                    hit.socket, identity, me, expectedKey = device.keyBytes,
                    expectedFingerprint = if (device.key == null) device.fingerprint else null, code = ::askForCode)
                failures = 0
                connected(control, hit.address)
                serve(control)
                throw IOException("lost")
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                dropped()
                when (e) {
                    is HandshakeException.IdentityChanged -> return fail("这台电脑的身份和上次不一样。如果你重装过它，请删除这台设备后重新添加。")
                    is HandshakeException.Denied -> return fail(e.why.ifEmpty { "电脑拒绝了连接" })
                    is HandshakeException.Version -> return fail("两边的 KadaRemote 版本不兼容，请都更新到最新版")
                    is HandshakeException.NoCode -> return fail("已取消配对")
                    is HandshakeException.BadSignature -> return fail("无法确认对方的身份，连接已中止")
                    is IOException -> {}
                    // A mistake of ours, which trying again would only hide.
                    else -> e.printStackTrace()
                }
                failures++
                // Keep trying while the desktop is open; otherwise say so after a second attempt.
                if (!wantsStream && failures >= 2) {
                    store.setReachability(deviceID, Reachability.Offline)
                    return fail(unreachable(device))
                }
                delay(min(3000L, 400L * failures))
            }
        }
    }

    private fun unreachable(device: SavedDevice): String {
        val tailnet = device.addresses.any { it.startsWith("100.") || it.endsWith(".ts.net") }
        if (tailnet && !LocalNetwork.hasTailnetAddress) return "这台设备没有连上 Tailscale。打开 Tailscale 后再试。"
        return "连不上这台电脑。请确认它开着、没有睡眠，并且 KadaRemote 正在运行。"
    }

    private fun fail(message: String) {
        _link.value = Link.Failed(message)
        _stream.value = Stream.Off
        wantsStream = false
        audio.stop()
        loop = null
    }

    private suspend fun askForCode(attemptsLeft: Int?): String? {
        presetCode?.let { preset -> presetCode = null; if (attemptsLeft == null) return preset }
        val request = CompletableDeferred<String?>()
        codeRequest = request
        _link.value = Link.NeedsCode(attemptsLeft)
        return request.await()
    }

    private fun connected(control: ControlLink, address: String) {
        this.control = control
        _link.value = Link.Connected
        store.setReachability(deviceID, Reachability.Online(0))
        store.update(deviceID) { d ->
            // What worked last time goes first next time.
            d.copy(key = Base64.getEncoder().encodeToString(control.peerKey), name = control.peer.name, model = control.peer.model,
                addresses = listOf(address) + (d.addresses - address))
        }
        control.send(ControlMessage.RequestHostInfo)
        if (wantsStream) requestStream() else {
            reloadThumbnail()
            reloadApps()
        }
    }

    private fun dropped() {
        _route.value = null
        _shielded.value = false
        control?.close()
        control = null
        media?.stop()
        media = null
        if (wantsStream) _stream.value = Stream.Interrupted
        _link.value = Link.Connecting
    }

    private suspend fun serve(control: ControlLink) = coroutineScope {
        lastEcho = MonoClock.micros()
        val heartbeat = launch {
            var n = 0
            while (true) {
                delay(2_000)
                control.send(ControlMessage.Ping(++n))
                // TCP alone can take a minute to notice that the network is gone.
                if (MonoClock.micros() - lastEcho > 9_000_000) control.close()
            }
        }
        // A short look at another app keeps the connection, a long one would only cost battery.
        val patience = launch {
            paused.collectLatest { if (it) { delay(60_000); control.close() } }
        }
        try {
            for (item in control.messages) {
                lastEcho = MonoClock.micros()
                handle(item.message, item.attachment)
            }
        } finally {
            heartbeat.cancel()
            patience.cancel()
        }
    }

    private fun handle(message: ControlMessage, attachment: ByteArray) {
        when (message) {
            is ControlMessage.Info -> {
                _info.value = message.info
                store.update(deviceID) { d ->
                    // Old DHCP leases pile up otherwise.
                    d.copy(os = message.info.os, macs = message.info.macs, addresses = (d.addresses + message.info.addresses).distinct().take(6))
                }
            }
            ControlMessage.Thumbnail -> saveThumbnail(attachment)
            is ControlMessage.Apps -> _apps.value = message.apps
            is ControlMessage.Started -> begin(message.session)
            is ControlMessage.Displays -> {
                _displays.value = message.displays
                _currentDisplay.value = message.current
            }
            is ControlMessage.Cursor -> cursor = Cursor(message.shape, attachment)
            is ControlMessage.ScreenLocked -> _screenLocked.value = message.locked
            is ControlMessage.TextFocus -> onTextFocus?.invoke(message.on)
            ControlMessage.SlideGrabbed -> onSlideGrabbed?.invoke()
            is ControlMessage.RouteChanged -> _route.value = message.route
            is ControlMessage.Shielded -> {
                if (!message.on && shielded.value && preferences.value.shield && wantsStream) notice.value = "有人在电脑上结束了隐私屏，电脑已经锁定。"
                _shielded.value = message.on
            }
            is ControlMessage.Clipboard -> onClipboard?.invoke(message.kind, attachment)
            is ControlMessage.Failed -> {
                notice.value = message.why
                if (stream.value == Stream.Starting) leaveDesktop()
            }
            is ControlMessage.SessionEnded -> {
                notice.value = message.reason
                media?.stop()
                media = null
                val running = loop
                fail(message.reason)
                control?.close()
                control = null
                running?.cancel()
            }
            else -> {}
        }
    }

    // MARK: Desktop

    fun enterDesktop(viewOnly: Boolean = false, selection: DisplaySelection = DisplaySelection.Main) {
        _viewOnly.value = viewOnly
        this.selection = selection
        wantsStream = true
        _stream.value = Stream.Starting
        audio.setMuted(!preferences.value.audio)
        if (link.value == Link.Connected) requestStream() else open()
    }

    fun leaveDesktop() {
        if (!wantsStream && stream.value == Stream.Off) return
        wantsStream = false
        media?.stop()
        media = null
        audio.stop()
        control?.send(ControlMessage.StopSession)
        _shielded.value = false
        _stream.value = Stream.Off
        _videoSize.value = Size.ZERO
    }

    private fun requestStream() {
        control?.send(ControlMessage.StartSession(selection, preferences.value.stream(viewOnly.value)))
    }

    private fun begin(started: SessionStarted) {
        val control = control ?: return
        if (!wantsStream) return
        _displays.value = started.displays
        _currentDisplay.value = started.current
        _screenLocked.value = started.locked
        media?.stop()
        val media = MediaReceiver(control.remote, started.connectionID.toInt(), control.keys, video, audio, MediaEvents())
        if (preferences.value.audio && !paused.value) audio.start()
        media.start()
        if (paused.value) media.pause()
        this.media = media
    }

    private inner class MediaEvents : MediaReceiver.Events {
        /** What arrives after leaving is of no interest any more. */
        private fun onMain(change: () -> Unit) { scope.launch { if (wantsStream) change() } }

        override fun stats(stats: SessionStats) = onMain { _stats.value = stats }
        override fun cursor(at: UnitPoint, visible: Boolean) = onMain { hostMovedCursor(at, visible) }
        override fun size(width: Int, height: Int) = onMain {
            _videoSize.value = Size(width.toDouble(), height.toDouble())
            _stream.value = Stream.Live
        }
        override fun failed(why: String) = onMain { notice.value = "媒体通道打不开：$why" }
        override fun stalled(stalled: Boolean) = onMain {
            if (stream.value == Stream.Live || stream.value == Stream.Interrupted) _stream.value = if (stalled) Stream.Interrupted else Stream.Live
        }
    }

    fun show(display: DisplaySelection) {
        selection = display
        control?.send(ControlMessage.SelectDisplay(display))
    }

    fun change(edit: (DevicePreferences) -> DevicePreferences) {
        val old = preferences.value
        val new = edit(old)
        if (new == old) return
        _preferences.value = new
        store.update(deviceID) { it.copy(preferences = new) }
        audio.setMuted(!new.audio)
        if (new.audio && stream.value == Stream.Live) audio.start()
        if (wantsStream && new.stream(viewOnly.value) != old.stream(viewOnly.value)) updateSettings(new.stream(viewOnly.value))
    }

    private fun updateSettings(settings: StreamSettings) { control?.send(ControlMessage.UpdateSettings(settings)) }

    fun setShield(on: Boolean) {
        if (on && preferences.value.shield && !shielded.value && wantsStream) {
            // Someone at the computer ended it: ask as if for the first time.
            val settings = preferences.value.stream(viewOnly.value)
            updateSettings(settings.copy(shield = null))
            updateSettings(settings)
        } else {
            change { it.copy(shield = on) }
        }
    }

    fun setViewOnly(value: Boolean) {
        _viewOnly.value = value
        updateSettings(preferences.value.stream(value))
    }

    /** Call when the app can no longer be seen: the computer stops sending pictures and sound, and nothing connects any more. */
    fun pause() {
        paused.value = true
        media?.pause()
        audio.stop()
    }

    /** Call when the app is back. */
    fun resume() {
        if (!paused.value) return
        paused.value = false
        if (!wantsStream) return
        if (preferences.value.audio) audio.start()
        media?.resume()
        control?.send(ControlMessage.Ping(0))
    }

    // MARK: Input

    fun send(vararg events: InputEvent) = send(events.asList())

    fun send(events: List<InputEvent>) {
        if (viewOnly.value) return
        media?.send(events)
        for (e in events) {
            // Shown at once; the host's own report arrives a round trip later.
            cursorPosition = when (e) {
                is InputEvent.Move -> e.to
                is InputEvent.Button -> e.at
                is InputEvent.Tap -> e.at
                is InputEvent.Slide -> e.at
                else -> continue
            }
            lastLocalMove = MonoClock.micros()
        }
    }

    private fun hostMovedCursor(p: UnitPoint, visible: Boolean) {
        cursorVisible = visible
        // While this side moves the pointer, the host's echoes are old news.
        if (MonoClock.micros() - lastLocalMove > stats.value.rtt * 1000L + 250_000) cursorPosition = p
    }

    /** Presses [usage] with [modifiers] held. */
    fun chord(modifiers: List<Int>, usage: Int) = send(
        modifiers.map { InputEvent.Key(it, true) } + InputEvent.Key(usage, true) + InputEvent.Key(usage, false) +
            modifiers.reversed().map { InputEvent.Key(it, false) })

    fun type(text: String) = send(InputEvent.text(text))
    fun perform(action: SystemAction) { control?.send(ControlMessage.Perform(action)) }
    fun setSoftKeyboard(active: Boolean) { control?.send(ControlMessage.SoftKeyboard(active)) }
    fun launch(app: AppInfo) { control?.send(ControlMessage.LaunchApp(app.id)) }
    fun sendClipboard(kind: ClipboardKind, data: ByteArray) { control?.send(ControlMessage.Clipboard(kind), data) }
    fun reloadApps() { control?.send(ControlMessage.RequestApps) }
    fun reloadThumbnail() { control?.send(ControlMessage.RequestThumbnail(900)) }

    fun saveThumbnail(jpeg: ByteArray) {
        store.saveThumbnail(deviceID, jpeg)
        _thumbnail.value++
    }

    /** Where a second connection to the same computer (for files) should go. */
    internal val endpoint: InetSocketAddress? get() = control?.remote
}

/**
 * A magic packet must be broadcast on the sleeping computer's own network, so ask every
 * other computer that is awake to send it. False when there is none.
 */
suspend fun wake(device: SavedDevice, store: DeviceStore, identity: DeviceIdentity, me: PeerDescription): Boolean {
    var asked = false
    for (helper in store.devices.value) {
        if (helper.id == device.id || helper.key == null || store.reachability.value[helper.id]?.isOnline != true) continue
        try {
            val hit = Prober.firstReachable(helper.addresses, helper.port) ?: continue
            val link = ControlLink.connect(hit.socket, identity, me, expectedKey = helper.keyBytes) { null }
            try {
                link.sendAndWait(ControlMessage.Wake(device.macs))
                delay(300)
                asked = true
            } finally { link.close() }
        } catch (e: CancellationException) { throw e } catch (_: Exception) {}
    }
    return asked
}
