package com.kadaliao.kadaremote

import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import android.provider.Settings
import com.kadaliao.kadaremote.core.DeviceStore
import com.kadaliao.kadaremote.core.DiscoveredDevice
import com.kadaliao.kadaremote.core.FileTransfers
import com.kadaliao.kadaremote.core.PairingLink
import com.kadaliao.kadaremote.core.PeerDescription
import com.kadaliao.kadaremote.core.RemoteSession
import com.kadaliao.kadaremote.core.RemoteTerminal
import com.kadaliao.kadaremote.core.SavedDevice
import com.kadaliao.kadaremote.core.TailnetPeer
import com.kadaliao.kadaremote.core.parseAddress
import com.kadaliao.kadaremote.desktop.DesktopModel
import com.kadaliao.kadaremote.terminal.TerminalBridge
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** This device's identity, its computers, and what is open. Lives as long as the process, on the main thread. */
class AppModel(private val app: Application) {
    /** An open computer and the picture that belongs to it. */
    class Session(val remote: RemoteSession, val video: VideoPlayer, val files: FileTransfers)

    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    val settings = AppSettings(app.getSharedPreferences("settings", Context.MODE_PRIVATE))
    val identity = Vault.identity(app)
    val store = DeviceStore(app.filesDir)
    val discovery = Discovery(app, scope)
    val isPhone = app.resources.configuration.smallestScreenWidthDp < 600
    // Computers pick the icon of a device by its model.
    private val me = PeerDescription(
        Settings.Global.getString(app.contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL, if (isPhone) "Android Phone" else "Android Pad")
    private val files = PhoneFiles(app)
    private val partials = app.cacheDir.resolve("downloads").apply { mkdirs() }
    private val sessions = HashMap<String, Session>()
    /** Codes that came with a QR code, used once. */
    private val codes = HashMap<String, String>()

    /** The computer whose page is shown. A link may open the same one anew, so every visit is an object of its own. */
    class Visit(val id: String)

    private val _selected = MutableStateFlow<Visit?>(null)
    val selected: StateFlow<Visit?> = _selected.asStateFlow()
    /** These take the whole screen and go on when Android makes the activity anew. */
    val desktop = MutableStateFlow<DesktopModel?>(null)
    val terminal = MutableStateFlow<TerminalBridge?>(null)
    val alert = MutableStateFlow<String?>(null)

    init { scope.launch(Dispatchers.IO) { PhoneFiles.tidy(app) } }

    /** Turns to the page of a computer, or back to the list; the computer whose page is left is let go. */
    fun select(id: String?) {
        val old = _selected.value
        if (old != null && old.id != id) closeSession(old.id)
        _selected.value = id?.let(::Visit)
        id?.let(::session)?.remote?.open()
    }

    fun enterDesktop(id: String, toWatch: Boolean = false) {
        val open = session(id) ?: return
        if (desktop.value == null) desktop.value = DesktopModel(app, this, open, toWatch)
    }

    /** [picture] is what was shown last. */
    fun leaveDesktop(picture: Bitmap?) {
        val model = desktop.value ?: return
        model.leave(picture)
        desktop.value = null
        model.session.reloadApps()
    }

    fun openTerminal(id: String) {
        val device = store.device(id) ?: return
        if (terminal.value == null) terminal.value = TerminalBridge(app, RemoteTerminal(id, store, identity, me, scope), device.title, id)
    }

    fun leaveTerminal() {
        val bridge = terminal.value ?: return
        terminal.value = null
        bridge.close()
        // It may have given up while the terminal went on trying.
        sessions[bridge.deviceID]?.remote?.open()
    }

    /** Nobody sees the app any more. */
    fun pause() {
        sessions.values.forEach { it.remote.pause() }
        terminal.value?.terminal?.pause()
    }

    fun resume() {
        sessions.values.forEach { it.remote.resume() }
        terminal.value?.terminal?.resume()
    }

    fun session(id: String): Session? {
        sessions[id]?.let { return it }
        val device = store.device(id) ?: return null
        val video = VideoPlayer()
        val remote = RemoteSession(device, store, identity, me, scope, video, SoundPlayer(), codes.remove(id))
        return Session(remote, video, FileTransfers(remote, store, identity, me, scope, files, partials)).also { sessions[id] = it }
    }

    private fun closeSession(id: String) {
        sessions.remove(id)?.let { it.files.close(); it.remote.close() }
    }

    fun remove(id: String) {
        if (selected.value?.id == id) select(null)
        closeSession(id)
        store.remove(id)
    }

    /** Opens what a QR code or a link leads to. */
    fun open(text: String): Boolean {
        val link = PairingLink.parse(text) ?: return false
        val device = store.add(SavedDevice(link.name, link.addresses, link.port, fingerprint = link.fingerprint))
        closeSession(device.id)
        link.code?.let { codes[device.id] = it }
        if (desktop.value != null) leaveDesktop(null)
        if (terminal.value != null) leaveTerminal()
        select(device.id)
        return true
    }

    /** Adds what was typed, an address or a pairing link, and opens its page. */
    fun add(input: String): Boolean {
        if (open(input)) return true
        select(store.add(parseAddress(input) ?: return false).id)
        return true
    }

    fun add(found: DiscoveredDevice) = select(store.add(found.toSaved()).id)

    suspend fun wake(device: SavedDevice) = com.kadaliao.kadaremote.core.wake(device, store, identity, me)

    /** Tailnet machines the connected computers told us about. */
    val knownPeers: List<TailnetPeer> get() = sessions.values.flatMap { it.remote.info.value?.peers.orEmpty() }.distinctBy { it.id }

    companion object {
        fun canAdd(input: String) = parseAddress(input) != null || PairingLink.parse(input) != null
    }
}
