package com.kadaliao.kadaremote.core

import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import java.util.Base64

object Wire {
    const val VERSION = 1
    const val DEFAULT_PORT = 47820
    const val SERVICE_TYPE = "_kadaremote._tcp"
    /** Tailscale's MTU is 1280; minus IPv6 and UDP headers that leaves 1232. */
    const val MAX_DATAGRAM = 1200
}

internal val wireJson = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    encodeDefaults = true
}

/** Foundation's `Data` in JSON. */
internal object Base64Bytes : KSerializer<ByteArray> {
    override val descriptor = PrimitiveSerialDescriptor("Data", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: ByteArray) = encoder.encodeString(Base64.getEncoder().encodeToString(value))
    override fun deserialize(decoder: Decoder): ByteArray = Base64.getDecoder().decode(decoder.decodeString())
}

/** Foundation's `Date` in JSON is seconds since 2001; here it is milliseconds since 1970. */
internal object ReferenceDate : KSerializer<Long> {
    private const val OFFSET = 978_307_200.0
    override val descriptor = PrimitiveSerialDescriptor("Date", PrimitiveKind.DOUBLE)
    override fun serialize(encoder: Encoder, value: Long) = encoder.encodeDouble(value / 1000.0 - OFFSET)
    override fun deserialize(decoder: Decoder): Long = ((decoder.decodeDouble() + OFFSET) * 1000).toLong()
}

// MARK: Payloads

@Serializable
data class PeerDescription(val name: String, val model: String)

@Serializable
enum class LinkPurpose { control, files, terminal }

@Serializable
data class TerminalRequest(
    /** The shell shown before, to go on with it. */
    val id: String? = null,
    /** How far its output has been shown. */
    val position: Long = 0,
    val columns: Int,
    val rows: Int,
    /** The computer's login password, as the user typed it. */
    val password: String? = null,
    /** In its place when the connection broke: what [TerminalOpened] brought for this shell. */
    val pass: String? = null,
) {
    /** Passwords stay out of logs. */
    override fun toString() = "TerminalRequest(id=$id, position=$position, $columns×$rows)"
}

@Serializable
class TerminalOpened(
    val id: String,
    /** Where the output that follows begins. Anywhere but at the position asked for, the viewer starts over with an empty screen. */
    val position: Long,
    /** Output before this is from earlier; questions in it have long been answered. */
    val end: Long,
    /** Leads back to this shell without the password. Kept in memory only, and as it came. */
    val pass: String,
)

@Serializable
data class TerminalClosed(val kind: Kind, val message: String) {
    @Serializable
    enum class Kind { exited, refused }
}

/** How packets travel between the two devices. */
@Serializable
data class Route(val kind: Kind, val via: String? = null) {
    @Serializable
    enum class Kind {
        /** Same network, without Tailscale. */
        local,
        /** Tailscale got through the routers in between. */
        direct,
        /** Tailscale found no direct way and passes everything through a server. */
        relay,
    }

    val title: String
        get() = when (kind) {
            Kind.local -> "局域网"
            Kind.direct -> "直连"
            Kind.relay -> "中转"
        }

    val detail: String
        get() = when (kind) {
            Kind.local -> "局域网直连，没有经过 Tailscale"
            Kind.direct -> "Tailscale 直连，没有经过中转"
            Kind.relay -> "Tailscale 中转" + (via?.let { "（$it）" } ?: "") + "，没有打通直连"
        }
}

@Serializable
enum class ClipboardKind { text, png }

enum class SystemAction {
    missionControl, showDesktop, appWindows, launchpad, spotlight, lockScreen, spaceLeft, spaceRight,
    volumeUp, volumeDown, mute, playPause, wakeDisplay,
    /** Next input source, for example from English to Chinese. */
    switchInputSource,
    /** Moves the frontmost window to the display that is being shown. */
    bringWindow,
}

@Serializable
data class TailnetPeer(val id: String, val name: String, val dnsName: String, val address: String, val os: String, val online: Boolean)

@Serializable
data class DisplayInfo(
    val id: Long, val name: String, val width: Int, val height: Int, val pixelWidth: Int, val pixelHeight: Int,
    val isMain: Boolean, val isVirtual: Boolean,
)

@Serializable
data class HostInfo(
    val name: String, val model: String, val os: String, val appVersion: String,
    val addresses: List<String>, val macs: List<String>, val displays: List<DisplayInfo>,
    val canCapture: Boolean, val canControl: Boolean, val canCreateDisplay: Boolean,
    val peers: List<TailnetPeer>, val home: String,
    /** Understands [InputEvent.Tap] and [InputEvent.Slide]; missing from hosts before 0.2. */
    val touch: Boolean? = null,
    /** Understands [DisplaySelection.Virtual], [StreamSettings.shield] and the newest system actions; missing from hosts before 0.3. */
    val screens: Boolean? = null,
    /** Whether terminals are allowed; missing from hosts before 0.4. */
    val terminal: Boolean? = null,
    /** Answers [ControlMessage.RequestPreview]; missing from hosts before 0.6. */
    val previews: Boolean? = null,
)

/** Which screen a session shows. */
sealed interface DisplaySelection {
    /** The host's main display. */
    data object Main : DisplaySelection
    data class Physical(val id: Long) : DisplaySelection
    /** A virtual display of this size in points, rendered at 2x, instead of the others. */
    data class Fitted(val width: Int, val height: Int) : DisplaySelection
    /** The same, but with [extends] it stands beside the others. 0×0 means as large as the computer's own main display. */
    data class Virtual(val width: Int, val height: Int, val extends: Boolean) : DisplaySelection

    val isVirtual: Boolean get() = this is Fitted || this is Virtual
}

@Serializable
data class StreamSettings(
    /** Longest side of the encoded picture in pixels; 0 keeps the display's own size. */
    val maxDimension: Int,
    val fps: Int,
    /** Upper bound; the rate controller works below it. */
    val maxKbps: Int,
    val audio: Boolean,
    val viewOnly: Boolean = false,
    /** Black out the computer's own displays. */
    val shield: Boolean? = null,
    /** Lock the computer before they show anything again. */
    val lockAfter: Boolean? = null,
)

@Serializable
data class SessionStarted(val connectionID: Long, val displays: List<DisplayInfo>, val current: Long, val locked: Boolean)

/** The attachment is a PNG at 2x. */
@Serializable
data class CursorShape(val width: Double, val height: Double, val hotX: Double, val hotY: Double)

@Serializable
class AppInfo(val id: String, val name: String, val running: Boolean, @Serializable(with = Base64Bytes::class) val icon: ByteArray)

@Serializable
data class FileOffer(val id: String, val name: String, val size: Long)

@Serializable
data class DirectoryListing(val path: String, val entries: List<Entry>, val error: String? = null) {
    @Serializable
    data class Entry(
        val name: String, val isDirectory: Boolean, val size: Long,
        /** Milliseconds since 1970. */
        @Serializable(with = ReferenceDate::class) val modified: Long,
    )
}

// MARK: Control messages

sealed interface ControlMessage {
    // Viewer to host.
    data object RequestHostInfo : ControlMessage
    data class RequestThumbnail(val maxWidth: Int) : ControlMessage
    data object RequestApps : ControlMessage
    data class LaunchApp(val bundleID: String) : ControlMessage
    data class StartSession(val display: DisplaySelection, val settings: StreamSettings) : ControlMessage
    data class UpdateSettings(val settings: StreamSettings) : ControlMessage
    data class SelectDisplay(val display: DisplaySelection) : ControlMessage
    data object StopSession : ControlMessage
    data class Perform(val action: SystemAction) : ControlMessage
    data class SoftKeyboard(val active: Boolean) : ControlMessage
    data class Wake(val macs: List<String>) : ControlMessage

    // Both directions.
    data class Clipboard(val kind: ClipboardKind) : ControlMessage
    data class Ping(val n: Int) : ControlMessage
    data class Pong(val n: Int) : ControlMessage

    // Host to viewer.
    data class Info(val info: HostInfo) : ControlMessage
    data object Thumbnail : ControlMessage
    data class Apps(val apps: List<AppInfo>) : ControlMessage
    data class Started(val session: SessionStarted) : ControlMessage
    data class Displays(val displays: List<DisplayInfo>, val current: Long) : ControlMessage
    data class Cursor(val shape: CursorShape) : ControlMessage
    data class ScreenLocked(val locked: Boolean) : ControlMessage
    /** The last tap put the caret into a text field, or took it out. */
    data class TextFocus(val on: Boolean) : ControlMessage
    /** The current slide drags something instead of scrolling. */
    data object SlideGrabbed : ControlMessage
    /** Sent after connecting and whenever it changes. */
    data class RouteChanged(val route: Route) : ControlMessage
    /** The computer's own displays are blacked out, or no longer are. */
    data class Shielded(val on: Boolean) : ControlMessage
    data class SessionEnded(val reason: String) : ControlMessage
    data class Failed(val why: String) : ControlMessage

    // File channel.
    data class ListDirectory(val path: String) : ControlMessage
    data class Directory(val listing: DirectoryListing) : ControlMessage
    data class UploadBegin(val offer: FileOffer) : ControlMessage
    data class UploadReady(val id: String, val offset: Long) : ControlMessage
    data class DownloadBegin(val id: String, val path: String, val offset: Long) : ControlMessage
    data class DownloadInfo(val offer: FileOffer) : ControlMessage
    data class FileChunk(val id: String) : ControlMessage
    data class FileEnd(val id: String) : ControlMessage
    data class FileDone(val id: String, val path: String) : ControlMessage
    data class FileFailed(val id: String, val message: String) : ControlMessage
    /** Asks for a picture of what is in a file, [side] pixels at its longest. */
    data class RequestPreview(val path: String, val side: Int) : ControlMessage
    /** The attachment is a JPEG, or empty when there is nothing to show. */
    data class Preview(val path: String, val side: Int) : ControlMessage

    // Terminal channel. Positions count the bytes the shell has written since it began.
    data class TerminalOpen(val request: TerminalRequest) : ControlMessage
    data class TerminalIsOpen(val opened: TerminalOpened) : ControlMessage
    /** Nothing opens before the computer's login password: ask again with one. Says what was wrong with the last. */
    data class TerminalLocked(val why: String?) : ControlMessage
    /** The attachment is what was typed. */
    data object TerminalInput : ControlMessage
    /** The attachment is what the shell wrote. */
    data object TerminalOutput : ControlMessage
    /** Everything before this position has been shown. */
    data class TerminalSeen(val position: Long) : ControlMessage
    data class TerminalResize(val columns: Int, val rows: Int) : ControlMessage
    /** Leaving without this keeps the shell running. */
    data object TerminalEnd : ControlMessage
    data class TerminalIsClosed(val closed: TerminalClosed) : ControlMessage
}

/**
 * Plaintext of one control frame: JSON length, JSON, attachment.
 *
 * The JSON is what Swift makes of an enum: `{"case":{"_0":first unnamed value,"name":named value}}`.
 */
internal object ControlCodec {
    fun encode(message: ControlMessage, attachment: ByteArray = EMPTY): ByteArray {
        val json = wireJson.encodeToString(JsonObject.serializer(), json(message)).encodeToByteArray()
        return ByteWriter(4 + json.size + attachment.size).run {
            u32(json.size)
            bytes(json)
            bytes(attachment)
            toByteArray()
        }
    }

    /** Null for messages this version does not know, so newer hosts can add some. */
    fun decode(data: ByteArray): Pair<ControlMessage, ByteArray>? {
        val r = ByteReader(data)
        val json = r.bytes(r.u32()).decodeToString()
        val message = try { message(wireJson.parseToJsonElement(json).jsonObject) } catch (_: IllegalArgumentException) { null }
        return message?.let { it to r.rest() }
    }

    val EMPTY = ByteArray(0)

    private fun case(name: String, vararg values: Pair<String, JsonElement?>) = buildJsonObject {
        put(name, buildJsonObject { for ((key, value) in values) if (value != null) put(key, value) })
    }

    private inline fun <reified T> tree(value: T): JsonElement = wireJson.encodeToJsonElement(kotlinx.serialization.serializer<T>(), value)
    private inline fun <reified T> read(value: JsonElement): T = wireJson.decodeFromJsonElement(kotlinx.serialization.serializer<T>(), value)
    private fun n(value: Number) = JsonPrimitive(value)
    private fun s(value: String) = JsonPrimitive(value)

    fun display(d: DisplaySelection): JsonObject = when (d) {
        DisplaySelection.Main -> case("main")
        is DisplaySelection.Physical -> case("physical", "_0" to n(d.id))
        is DisplaySelection.Fitted -> case("fitted", "width" to n(d.width), "height" to n(d.height))
        is DisplaySelection.Virtual -> case("virtual", "width" to n(d.width), "height" to n(d.height), "extends" to JsonPrimitive(d.extends))
    }

    fun json(m: ControlMessage): JsonObject = when (m) {
        ControlMessage.RequestHostInfo -> case("requestHostInfo")
        is ControlMessage.RequestThumbnail -> case("requestThumbnail", "maxWidth" to n(m.maxWidth))
        ControlMessage.RequestApps -> case("requestApps")
        is ControlMessage.LaunchApp -> case("launchApp", "bundleID" to s(m.bundleID))
        is ControlMessage.StartSession -> case("startSession", "_0" to buildJsonObject { put("display", display(m.display)); put("settings", tree(m.settings)) })
        is ControlMessage.UpdateSettings -> case("updateSettings", "_0" to tree(m.settings))
        is ControlMessage.SelectDisplay -> case("selectDisplay", "_0" to display(m.display))
        ControlMessage.StopSession -> case("stopSession")
        is ControlMessage.Perform -> case("systemAction", "_0" to s(m.action.name))
        is ControlMessage.SoftKeyboard -> case("softKeyboard", "active" to JsonPrimitive(m.active))
        is ControlMessage.Wake -> case("wake", "macs" to tree(m.macs))
        is ControlMessage.Clipboard -> case("clipboard", "_0" to s(m.kind.name))
        is ControlMessage.Ping -> case("ping", "_0" to n(m.n))
        is ControlMessage.Pong -> case("pong", "_0" to n(m.n))
        is ControlMessage.ListDirectory -> case("listDirectory", "path" to s(m.path))
        is ControlMessage.UploadBegin -> case("uploadBegin", "_0" to tree(m.offer))
        is ControlMessage.DownloadBegin -> case("downloadBegin", "id" to s(m.id), "path" to s(m.path), "offset" to n(m.offset))
        is ControlMessage.FileChunk -> case("fileChunk", "id" to s(m.id))
        is ControlMessage.FileEnd -> case("fileEnd", "id" to s(m.id))
        is ControlMessage.FileFailed -> case("fileFailed", "id" to s(m.id), "message" to s(m.message))
        is ControlMessage.RequestPreview -> case("requestPreview", "path" to s(m.path), "side" to n(m.side))
        is ControlMessage.TerminalOpen -> case("terminalOpen", "_0" to tree(m.request))
        ControlMessage.TerminalInput -> case("terminalInput")
        is ControlMessage.TerminalSeen -> case("terminalSeen", "_0" to n(m.position))
        is ControlMessage.TerminalResize -> case("terminalResize", "columns" to n(m.columns), "rows" to n(m.rows))
        ControlMessage.TerminalEnd -> case("terminalEnd")
        else -> throw IllegalArgumentException("only a computer sends ${m::class.simpleName}")
    }

    private fun message(root: JsonObject): ControlMessage? {
        val (name, body) = root.entries.singleOrNull() ?: return null
        val values = body.jsonObject
        fun value(key: String = "_0"): JsonElement = values[key] ?: throw IllegalArgumentException(key)
        fun text(key: String = "_0") = value(key).jsonPrimitive.content
        fun flag() = value().jsonPrimitive.boolean
        return when (name) {
            "clipboard" -> ControlMessage.Clipboard(read(value()))
            "ping" -> ControlMessage.Ping(value().jsonPrimitive.int)
            "pong" -> ControlMessage.Pong(value().jsonPrimitive.int)
            "hostInfo" -> ControlMessage.Info(read(value()))
            "thumbnail" -> ControlMessage.Thumbnail
            "apps" -> ControlMessage.Apps(wireJson.decodeFromJsonElement(ListSerializer(AppInfo.serializer()), value()))
            "sessionStarted" -> ControlMessage.Started(read(value()))
            "displays" -> ControlMessage.Displays(read(value()), value("current").jsonPrimitive.long)
            "cursorShape" -> ControlMessage.Cursor(read(value()))
            "screenLocked" -> ControlMessage.ScreenLocked(flag())
            "textFocus" -> ControlMessage.TextFocus(flag())
            "slideGrabbed" -> ControlMessage.SlideGrabbed
            "route" -> ControlMessage.RouteChanged(read(value()))
            "shielded" -> ControlMessage.Shielded(flag())
            "sessionEnded" -> ControlMessage.SessionEnded(text("reason"))
            "failed" -> ControlMessage.Failed(text())
            "directory" -> ControlMessage.Directory(read(value()))
            "uploadReady" -> ControlMessage.UploadReady(text("id"), value("offset").jsonPrimitive.long)
            "downloadInfo" -> ControlMessage.DownloadInfo(read(value()))
            "fileChunk" -> ControlMessage.FileChunk(text("id"))
            "fileEnd" -> ControlMessage.FileEnd(text("id"))
            "fileDone" -> ControlMessage.FileDone(text("id"), text("path"))
            "fileFailed" -> ControlMessage.FileFailed(text("id"), text("message"))
            "preview" -> ControlMessage.Preview(text("path"), value("side").jsonPrimitive.int)
            "terminalOpened" -> ControlMessage.TerminalIsOpen(read(value()))
            "terminalLocked" -> ControlMessage.TerminalLocked(values["_0"]?.jsonPrimitive?.contentOrNull)
            "terminalOutput" -> ControlMessage.TerminalOutput
            "terminalClosed" -> ControlMessage.TerminalIsClosed(read(value()))
            else -> null
        }
    }
}
