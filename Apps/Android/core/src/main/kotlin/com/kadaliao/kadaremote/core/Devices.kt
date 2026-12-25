package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.net.SocketException
import java.net.URI
import java.net.URLDecoder
import java.util.Base64
import java.util.UUID
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** How a session looks when it opens. */
@Serializable
enum class QualityLevel(val title: String, val detail: String, internal val maxDimension: Int, internal val maxKbps: Int) {
    saver("省流", "720p，最高 2 Mbps", 1280, 2_000),
    standard("标准", "1080p，最高 8 Mbps", 1920, 8_000),
    high("高清", "2K，最高 25 Mbps", 2560, 25_000),
    original("原画", "电脑原始分辨率，最高 80 Mbps", 0, 80_000),
}

/** Text size on a virtual display that has the shape of this device: points on the computer per dp here. */
@Serializable
enum class FittedText(val title: String, private val phone: Double, private val tablet: Double) {
    large("大字", 1.25, 0.85), medium("标准", 1.5, 1.0), small("更多内容", 1.9, 1.25);

    fun size(area: Size, onPhone: Boolean): Pair<Int, Int> {
        // The smallest side of a virtual display, in points, that macOS still draws sharply.
        val k = max(if (onPhone) phone else tablet, 540 / max(1.0, min(area.width, area.height)))
        return ((area.width * k).roundToInt() and 1.inv()) to ((area.height * k).roundToInt() and 1.inv())
    }
}

/** How large a virtual display is. */
@Serializable
enum class VirtualSize(val title: String) {
    /** As large as the computer's own display, so nothing on it changes place. */
    computer("和电脑一样"),
    /** The shape of the device in the user's hand; [FittedText] sets how much fits on it. */
    device("适配这台设备"),
    compact("1440×900"), desktop("1920×1080"), large("2560×1440"),
    /** The device held upright, for pages that are read rather than worked on. */
    upright("竖屏");

    /** Follows the device, so the text size can be chosen. */
    val isShaped: Boolean get() = this == device || this == upright

    fun points(area: Size, text: FittedText, onPhone: Boolean): Pair<Int, Int> = when (this) {
        computer -> 0 to 0
        device -> text.size(area, onPhone)
        upright -> text.size(Size(min(area.width, area.height), max(area.width, area.height)), onPhone)
        compact -> 1440 to 900
        desktop -> 1920 to 1080
        large -> 2560 to 1440
    }
}

@Serializable
data class DevicePreferences(
    val quality: QualityLevel = QualityLevel.high,
    val fps: Int = 60,
    val audio: Boolean = true,
    /** Open on a virtual display instead of the computer's own. */
    val virtual: Boolean = false,
    val fittedText: FittedText = FittedText.medium,
    val virtualSize: VirtualSize = VirtualSize.computer,
    /** The virtual display stands beside the computer's own instead of replacing them. */
    val extends: Boolean = false,
    /** Black out the computer's own displays while connected. */
    val shield: Boolean = false,
    val lockAfter: Boolean = true,
) {
    /** [modern] hosts know virtual displays that stand beside the others. */
    fun virtualDisplay(area: Size, onPhone: Boolean, modern: Boolean): DisplaySelection {
        // Older hosts can't tell their own size.
        val size = if (virtualSize == VirtualSize.computer && !modern) VirtualSize.desktop else virtualSize
        val (w, h) = size.points(area, fittedText, onPhone)
        return if (modern) DisplaySelection.Virtual(w, h, extends) else DisplaySelection.Fitted(w, h)
    }

    fun stream(viewOnly: Boolean) = StreamSettings(
        quality.maxDimension, if (quality == QualityLevel.saver) min(fps, 30) else fps, quality.maxKbps, audio, viewOnly,
        shield = if (shield) true else null, lockAfter = if (shield) lockAfter else null)
}

@Serializable
data class SavedDevice(
    val name: String,
    val addresses: List<String>,
    val port: Int = Wire.DEFAULT_PORT,
    val id: String = UUID.randomUUID().toString(),
    /** The host's public key in Base64; null until the first successful connection. */
    val key: String? = null,
    /** From a QR code, checked on the first connection. */
    val fingerprint: String? = null,
    val customName: String? = null,
    val model: String = "",
    val os: String = "",
    val macs: List<String> = emptyList(),
    val preferences: DevicePreferences = DevicePreferences(),
) {
    val title: String get() = customName ?: name
    val isLaptop: Boolean get() = "book" in model.lowercase()
    val keyBytes: ByteArray? get() = key?.let(Base64.getDecoder()::decode)
    /** What identifies the computer, as far as it is known. */
    val print: String? get() = keyBytes?.let(DeviceIdentity::fingerprint) ?: fingerprint
}

sealed interface Reachability {
    data object Checking : Reachability
    data class Online(val milliseconds: Int) : Reachability
    data object Offline : Reachability

    val isOnline: Boolean get() = this is Online
    val label: String
        get() = when (this) {
            Checking -> "检查中"
            is Online -> "在线"
            Offline -> "离线"
        }
}

/** Opens TCP connections to find which address answers first. */
object Prober {
    class Hit(val socket: Socket, val address: String, val milliseconds: Int)

    /** The caller owns the socket of the result. */
    suspend fun firstReachable(addresses: List<String>, port: Int, timeout: Int = 4_000): Hit? {
        // On its own, so that a name that takes long to look up holds nobody up.
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val results = Channel<Hit?>(Channel.UNLIMITED, onUndeliveredElement = { it?.socket?.close() })
        addresses.forEachIndexed { i, address ->
            scope.launch {
                // A short head start for the preferred address.
                delay(i * 120L)
                val hit = probe(address, port, timeout)
                if (!results.trySend(hit).isSuccess) hit?.socket?.close()
            }
        }
        try {
            repeat(addresses.size) { results.receive()?.let { return it } }
            return null
        } finally {
            results.cancel()
            scope.cancel()
        }
    }

    private fun probe(address: String, port: Int, timeout: Int): Hit? {
        val socket = Socket()
        val started = MonoClock.micros()
        return try {
            socket.connect(InetSocketAddress(address, port), timeout)
            Hit(socket, address, ((MonoClock.micros() - started) / 1000).toInt())
        } catch (_: Exception) {  // Also a SecurityException while the network permission is missing.
            socket.close()
            null
        }
    }
}

/**
 * Puts [data] in place of this file. It is written beside the old one and has to reach the disk
 * before the rename: otherwise a power cut can leave an empty file under the final name.
 */
fun File.replaceWith(data: ByteArray) {
    val fresh = File("$path.new")
    FileOutputStream(fresh).use { it.write(data); it.fd.sync() }
    if (!fresh.renameTo(this)) throw IOException("cannot replace $name")
}

/** Computers this viewer knows, saved between launches. Used on the main thread. */
class DeviceStore(directory: File) {
    private val file = File(directory, "devices.json")
    private val thumbnails = File(directory, "thumbnails").apply { mkdirs() }
    private val _devices = MutableStateFlow(load())
    private val _reachability = MutableStateFlow<Map<String, Reachability>>(emptyMap())
    val devices: StateFlow<List<SavedDevice>> = _devices.asStateFlow()
    val reachability: StateFlow<Map<String, Reachability>> = _reachability.asStateFlow()

    private fun load(): List<SavedDevice> = try {
        wireJson.decodeFromString(ListSerializer(SavedDevice.serializer()), file.readText())
    } catch (_: IOException) { emptyList() } catch (_: IllegalArgumentException) { emptyList() }

    private fun save(new: List<SavedDevice>) {
        _devices.value = new
        try {
            file.replaceWith(wireJson.encodeToString(ListSerializer(SavedDevice.serializer()), new).toByteArray())
        } catch (_: IOException) {}
    }

    fun device(id: String): SavedDevice? = devices.value.firstOrNull { it.id == id }

    /** Adds a computer, or updates the entry that already stands for it. */
    fun add(new: SavedDevice): SavedDevice {
        val known = devices.value.firstOrNull { old ->
            if (old.key != null && new.print != null) old.print == new.print
            else old.port == new.port && old.addresses.any(new.addresses::contains)
        }
        if (known == null) { save(devices.value + new); return new }
        update(known.id) { it.copy(addresses = (new.addresses + it.addresses).distinct(), fingerprint = if (it.key == null) new.fingerprint else it.fingerprint) }
        return device(known.id)!!
    }

    fun update(id: String, change: (SavedDevice) -> SavedDevice) {
        val new = devices.value.map { if (it.id == id) change(it) else it }
        if (new != devices.value) save(new)
    }

    fun remove(id: String) {
        thumbnail(id).delete()
        _reachability.update { it - id }
        save(devices.value.filter { it.id != id })
    }

    fun setReachability(id: String, value: Reachability) = _reachability.update { it + (id to value) }

    /** Asks every computer whether it answers. */
    suspend fun refresh() = coroutineScope {
        for (d in devices.value) {
            if (d.id !in reachability.value) setReachability(d.id, Reachability.Checking)
            launch {
                val hit = Prober.firstReachable(d.addresses, d.port, 3_000)
                hit?.socket?.close()
                if (device(d.id) != null) setReachability(d.id, hit?.let { Reachability.Online(it.milliseconds) } ?: Reachability.Offline)
            }
        }
    }

    fun thumbnail(id: String) = File(thumbnails, "$id.jpg")
    fun saveThumbnail(id: String, jpeg: ByteArray) { try { thumbnail(id).writeBytes(jpeg) } catch (_: IOException) {} }
}

/** A computer found nearby or on the tailnet that is not saved yet. */
data class DiscoveredDevice(
    val name: String, val model: String, val addresses: List<String>, val port: Int, val fingerprint: String?, val viaTailnet: Boolean,
) {
    fun toSaved() = SavedDevice(name, addresses, port, fingerprint = fingerprint, model = model)

    companion object {
        /** Checks which tailnet machines run KadaRemote. */
        suspend fun probe(peers: List<TailnetPeer>, port: Int = Wire.DEFAULT_PORT): List<DiscoveredDevice> = coroutineScope {
            peers.filter { it.online }.map { p ->
                async {
                    val hit = Prober.firstReachable(listOf(p.address), port, 3_000) ?: return@async null
                    hit.socket.close()
                    DiscoveredDevice(p.name, "", listOf(p.address, p.dnsName).filter(String::isNotEmpty), port, null, true)
                }
            }.awaitAll().filterNotNull().sortedBy { it.name }
        }
    }
}

object LocalNetwork {
    /** Whether this device itself is on a tailnet right now. */
    val hasTailnetAddress: Boolean
        get() = try {
            NetworkInterface.getNetworkInterfaces().asSequence().flatMap { it.inetAddresses.asSequence() }.any { it is Inet4Address && it.isTailnet }
        } catch (_: SocketException) { false }
}

/** Contents of the QR code a host shows and of the links that open the app. */
data class PairingLink(val name: String, val addresses: List<String>, val port: Int, val fingerprint: String, val code: String?) {
    companion object {
        fun parse(text: String): PairingLink? {
            val url = try { URI(text.trim()) } catch (_: Exception) { return null }
            if (url.scheme != "kadaremote" || url.host != "pair") return null
            val items = (url.rawQuery ?: "").split("&").mapNotNull { item ->
                val at = item.indexOf('=')
                // A plus sign stands for itself in these links.
                if (at < 0) null else item.take(at) to URLDecoder.decode(item.substring(at + 1).replace("+", "%2B"), "UTF-8")
            }.toMap()
            val addresses = (items["a"] ?: "").split(",").filter(String::isNotEmpty)
            val fingerprint = items["f"] ?: ""
            if (addresses.isEmpty() || fingerprint.isEmpty()) return null
            val port = items["p"]?.toIntOrNull()?.takeIf { it in 1..65535 } ?: Wire.DEFAULT_PORT
            return PairingLink(items["n"] ?: addresses[0], addresses, port, fingerprint, items["c"])
        }
    }
}

/** What people type or paste: an address, `address:port` or a device name. */
fun parseAddress(input: String): SavedDevice? {
    val text = input.trim()
    if (text.isEmpty() || text.any { it.isWhitespace() || it == '/' }) return null
    // An IPv6 address has several colons and no port here.
    val parts = text.split(":")
    if (parts.size != 2) return SavedDevice(text, listOf(text))
    val port = parts[1].toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
    return if (parts[0].isEmpty()) null else SavedDevice(parts[0], listOf(parts[0]), port)
}
