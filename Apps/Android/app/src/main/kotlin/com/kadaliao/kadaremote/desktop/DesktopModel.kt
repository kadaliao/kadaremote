package com.kadaliao.kadaremote.desktop

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.view.KeyEvent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.AppSettings
import com.kadaliao.kadaremote.KeyboardTab
import com.kadaliao.kadaremote.Typist
import com.kadaliao.kadaremote.core.Box
import com.kadaliao.kadaremote.core.ClipboardKind
import com.kadaliao.kadaremote.core.DisplayInfo
import com.kadaliao.kadaremote.core.DisplaySelection
import com.kadaliao.kadaremote.core.FittedText
import com.kadaliao.kadaremote.core.InputEvent
import com.kadaliao.kadaremote.core.Keys
import com.kadaliao.kadaremote.core.Momentum
import com.kadaliao.kadaremote.core.MouseButton
import com.kadaliao.kadaremote.core.PicturePush
import com.kadaliao.kadaremote.core.PointerMode
import com.kadaliao.kadaremote.core.RemoteSession
import com.kadaliao.kadaremote.core.ScrollPhase
import com.kadaliao.kadaremote.core.Size
import com.kadaliao.kadaremote.core.SwipeDirection
import com.kadaliao.kadaremote.core.SystemAction
import com.kadaliao.kadaremote.core.TouchAction
import com.kadaliao.kadaremote.core.TouchInterpreter
import com.kadaliao.kadaremote.core.UnitPoint
import com.kadaliao.kadaremote.core.Vec
import com.kadaliao.kadaremote.core.Viewport
import com.kadaliao.kadaremote.core.VirtualSize
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.math.max

/** What the finger is doing, for the marks drawn under it. */
sealed interface TouchMark {
    data class Tap(val at: Vec) : TouchMark
    data object Hold : TouchMark
    data object Lift : TouchMark
}

/** A key that stays down for the next one: tap to arm, tap again to lock. */
enum class StickyState { Off, Armed, Locked }

enum class Haptic { Hold, Light, Key }

/**
 * State and behaviour of the open desktop, shared by the touch surface, the floating
 * ball, the control panel and the keyboards. Lengths are in dp.
 */
class DesktopModel(private val context: Context, app: AppModel, open: AppModel.Session, private val opensToWatch: Boolean) : Typist {
    val session: RemoteSession = open.remote
    val video = open.video
    val files = open.files
    val settings: AppSettings = app.settings
    val isPhone = app.isPhone
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    /** Goes on after the desktop is left. */
    private val appScope = app.scope

    var panelOpen by mutableStateOf(false)
    var keyboard by mutableStateOf<KeyboardTab?>(null)
        private set
    var filesOpen by mutableStateOf(false)
    /** Letters the input method has not committed yet. */
    override var composing by mutableStateOf("")
    val sticky = mutableStateMapOf<Int, StickyState>()
    var toast by mutableStateOf<String?>(null)
        private set
    /** The computer has a virtual display for this session. */
    var isVirtual by mutableStateOf(false)
        private set
    /** Shown in a small window over other apps. */
    var inSmallWindow by mutableStateOf(false)
        private set

    val viewport = Viewport()
    val interpreter = TouchInterpreter()
    private var momentum: Momentum? = null

    /** One finger pushing what is under it: the picture, or the content itself. */
    private class Push(val at: UnitPoint) {
        /** The computer has been told; the content moves. */
        var opened = false
        val rule = PicturePush()
    }

    private var push: Push? = null
    /** What is coasting: the content on the computer, or only the picture here. */
    private var coastScrolls = false
    private var openedByTap = false
    private var leaving = false
    /** The current slide drags something; see [grabbed]. */
    private var grab = false
    var onMark: ((TouchMark) -> Unit)? = null
    var onHaptic: ((Haptic) -> Unit)? = null
    /** A mouse or trackpad is attached and was used last, so its pointer is shown. */
    var usesPointerDevice = false
    private var toasting: Job? = null
    private var refit: Job? = null
    /** The display asked for last. */
    private var asked: DisplaySelection = DisplaySelection.Main
    /** The shape a virtual display takes after this device. */
    private var device = Size.ZERO
    /** Asked to lie down on opening and not there yet. */
    private var turning = false
    private var started = false

    init {
        interpreter.mode = settings.pointerMode
        interpreter.speed = settings.pointerSpeed.toDouble()
        session.onClipboard = ::received
        session.onTextFocus = ::textFocus
        session.onSlideGrabbed = ::grabbed
    }

    var pointerMode: PointerMode
        get() = settings.pointerMode
        set(value) { settings.pointerMode = value; interpreter.mode = value }

    var pointerSpeed: Float
        get() = settings.pointerSpeed
        set(value) { settings.pointerSpeed = value; interpreter.speed = value.toDouble() }

    // MARK: Session

    /** Computer screens are wide. Whoever turned the phone upright last time gets that again. */
    val opensInLandscape = isPhone && !settings.desktopPortrait

    /**
     * Called with the picture area on first layout, on rotation and on window resizing.
     * [lying] is the area this phone has when it lies on its side.
     */
    fun areaChanged(area: Box, lying: Size) {
        if (area.width < 50 || area.height < 50 || leaving || area == viewport.area) return
        val portrait = area.height > area.width
        val turned = portrait != (viewport.area.height > viewport.area.width)
        viewport.area = area
        // Upright, a wide screen shown whole would be a small strip.
        viewport.fills = isPhone && portrait && !inSmallWindow
        viewport.center(session.cursorPosition)
        if (inSmallWindow) return
        // A phone keeps its virtual display when it is turned; only the view of it changes.
        device = if (isPhone) lying else Size(area.width, area.height)
        if (!started) {
            started = true
            turning = opensInLandscape && portrait
            isVirtual = !opensToWatch && session.preferences.value.virtual && session.info.value?.canCreateDisplay != false
            asked = if (isVirtual) virtualDisplay else DisplaySelection.Main
            session.enterDesktop(opensToWatch, asked)
            return
        }
        if (turning && portrait) return
        turning = false
        if (isPhone) settings.desktopPortrait = portrait
        if (turned && keyboard != null && keyboard != KeyboardTab.Shortcuts) changeKeyboard(usualKeyboard)
        // Wait for the window to settle: every step would resize the computer's screen.
        refit?.cancel()
        refit = scope.launch {
            delay(350)
            followDevice()
        }
    }

    fun smallWindow(on: Boolean) {
        if (inSmallWindow == on) return
        inSmallWindow = on
        closeKeyboard()
        panelOpen = false
        viewport.fills = !on && isPhone && viewport.area.height > viewport.area.width
    }

    // MARK: Displays

    /** Hosts before 0.3 only know a virtual display that replaces the others. */
    val hasScreenChoices: Boolean get() = session.info.value?.screens == true

    private val virtualDisplay: DisplaySelection get() = session.preferences.value.virtualDisplay(device, isPhone, hasScreenChoices)

    private fun ask(new: DisplaySelection) {
        asked = new
        session.show(new)
    }

    private fun followDevice() { if (isVirtual && asked.isVirtual && asked != virtualDisplay) ask(virtualDisplay) }

    fun useVirtual(on: Boolean) {
        isVirtual = on
        session.change { it.copy(virtual = on) }
        ask(if (on) virtualDisplay else DisplaySelection.Main)
    }

    fun setVirtualSize(size: VirtualSize) {
        session.change { it.copy(virtualSize = size) }
        if (isVirtual) ask(virtualDisplay)
    }

    fun setText(size: FittedText) {
        session.change { it.copy(fittedText = size) }
        if (isVirtual) ask(virtualDisplay)
    }

    fun setExtends(on: Boolean) {
        session.change { it.copy(extends = on) }
        if (isVirtual) ask(virtualDisplay)
    }

    fun show(display: DisplayInfo) = ask(if (display.isVirtual) virtualDisplay else DisplaySelection.Physical(display.id))

    /** Compares what the computer does with what was asked for. */
    fun checkDisplay() {
        if (isVirtual && session.displays.value.none { it.isVirtual }) {
            isVirtual = false
            // Gone after a reconnection while another display was being shown: nothing to report.
            if (asked.isVirtual) say("这台电脑没能建出虚拟屏幕，先显示它自己的屏幕")
        }
        if (session.preferences.value.shield && !session.shielded.value) say("这台电脑不支持隐私屏，它的显示器上看得到画面")
    }

    /** [picture] is what was shown last. */
    fun leave(picture: Bitmap?) {
        if (leaving) return
        leaving = true
        closeKeyboard()
        scope.cancel()
        session.onClipboard = null
        session.onTextFocus = null
        session.onSlideGrabbed = null
        picture?.let {
            appScope.launch {
                session.saveThumbnail(withContext(Dispatchers.Default) { ByteArrayOutputStream().apply { it.compress(Bitmap.CompressFormat.JPEG, 82, this) }.toByteArray() })
            }
        }
        session.leaveDesktop()
    }

    fun say(text: String) {
        toast = text
        toasting?.cancel()
        toasting = scope.launch {
            delay(2_200)
            toast = null
        }
    }

    // MARK: Clipboard

    private val clipboard get() = context.getSystemService(ClipboardManager::class.java)

    private fun received(kind: ClipboardKind, data: ByteArray) {
        if (!settings.syncsClipboard) return
        val clip = when (kind) {
            ClipboardKind.text -> ClipData.newPlainText("KadaRemote", data.decodeToString())
            ClipboardKind.png -> {
                // One file each, since apps may read it long after something else was copied.
                val folder = File(context.cacheDir, "clipboard").apply { mkdirs() }
                folder.listFiles()?.sortedByDescending { it.lastModified() }?.drop(4)?.forEach { it.delete() }
                val file = File(folder, "${System.currentTimeMillis()}.png").apply { writeBytes(data) }
                ClipData.newUri(context.contentResolver, "KadaRemote", FileProvider.getUriForFile(context, "${context.packageName}.files", file))
            }
        }
        try { clipboard.setPrimaryClip(clip) } catch (_: RuntimeException) { return }  // Too large to hand over.
        say("已同步电脑剪贴板")
    }

    /** Puts what this device has copied on the computer's clipboard and pastes it. */
    fun paste() {
        val item = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)
        val image = item?.uri?.takeIf { context.contentResolver.getType(it)?.startsWith("image/") == true }
        panelOpen = false
        scope.launch {
            val png = image?.let { uri ->
                withContext(Dispatchers.IO) {
                    try {
                        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, uri)) { d, _, _ -> d.allocator = ImageDecoder.ALLOCATOR_SOFTWARE }
                        ByteArrayOutputStream().apply { bitmap.compress(Bitmap.CompressFormat.PNG, 100, this) }.toByteArray()
                    } catch (_: Exception) { null }
                }
            }
            val text = item?.coerceToText(context)?.toString().orEmpty()
            when {
                png != null -> session.sendClipboard(ClipboardKind.png, png)
                image == null && text.isNotEmpty() -> session.sendClipboard(ClipboardKind.text, text.encodeToByteArray())
                else -> { say("剪贴板里没有能粘贴的内容"); return@launch }
            }
            // Input and clipboard travel separately; let the clipboard arrive first.
            delay(150L + 2 * session.stats.value.rtt)
            session.chord(listOf(Keys.LEFT_COMMAND), 0x19)
        }
    }

    // MARK: Keys

    fun cycle(key: Int) {
        sticky[key] = when (sticky[key] ?: StickyState.Off) {
            StickyState.Off -> StickyState.Armed
            StickyState.Armed -> StickyState.Locked
            StickyState.Locked -> StickyState.Off
        }
    }

    private val held: List<Int> get() = sticky.filterValues { it != StickyState.Off }.keys.sorted()

    private fun releaseArmed() { for ((k, v) in sticky.toMap()) if (v == StickyState.Armed) sticky[k] = StickyState.Off }

    /** A key press with whatever modifiers are armed. */
    fun press(usage: Int, shift: Boolean = false) {
        val modifiers = held
        session.chord(if (shift && Keys.LEFT_SHIFT !in modifiers) modifiers + Keys.LEFT_SHIFT else modifiers, usage)
        releaseArmed()
    }

    /** Text the input method committed. With ⌘ or ⌃ armed it is a shortcut, not text. */
    override fun type(text: String) {
        val stroke = if (held.isNotEmpty() && text.length == 1) Keys.stroke(text[0]) else null
        if (stroke != null) press(stroke.usage, stroke.shift) else session.type(text)
        revealPointer()
    }

    override fun enter() = press(Keys.RETURN)

    override fun delete(before: Int, after: Int) {
        repeat(before) { press(Keys.DELETE) }
        repeat(after) { press(Keys.FORWARD_DELETE) }
    }

    override fun key(event: KeyEvent): Boolean {
        val usage = HardwareKeys.usage(event)
        val c = event.unicodeChar
        if (usage != null) press(usage, event.isShiftPressed) else if (c > 0) type(String(Character.toChars(c))) else return false
        return true
    }

    private val isWide get() = isPhone && viewport.area.width > viewport.area.height

    /**
     * The system's keyboard takes over half of a phone lying on its side, so there the
     * low one drawn by this app comes up, unless the user has picked another.
     */
    private val usualKeyboard: KeyboardTab get() = if (isWide) settings.wideKeyboard else settings.tallKeyboard

    fun openKeyboard() {
        openedByTap = false
        changeKeyboard(usualKeyboard)
    }

    fun closeKeyboard() {
        openedByTap = false
        changeKeyboard(null)
    }

    /** Chosen by hand, so it is remembered for this way of holding the phone. */
    fun pickKeyboard(tab: KeyboardTab) {
        if (tab != KeyboardTab.Shortcuts) { if (isWide) settings.wideKeyboard = tab else settings.tallKeyboard = tab }
        changeKeyboard(tab)
    }

    private fun changeKeyboard(tab: KeyboardTab?) {
        if (keyboard == tab) return
        if ((keyboard == KeyboardTab.Text) != (tab == KeyboardTab.Text)) session.setSoftKeyboard(tab == KeyboardTab.Text)
        keyboard = tab
        composing = ""
        if (tab == null) {
            sticky.clear()
            viewport.covered = 0.0
        }
        panelOpen = false
    }

    fun switchInputSource() { if (hasScreenChoices) session.perform(SystemAction.switchInputSource) else session.chord(listOf(Keys.LEFT_CONTROL), Keys.SPACE) }

    private fun textFocus(on: Boolean) {
        if (pointerMode != PointerMode.Touch || !settings.keyboardFollowsTaps) return
        if (on && keyboard == null && !panelOpen) {
            openKeyboard()
            openedByTap = true
        } else if (!on && openedByTap) {
            closeKeyboard()
        }
    }

    fun keyboardCovers(height: Double) {
        // A keyboard on its way out still reports where it is.
        viewport.covered = if (keyboard == null) 0.0 else max(0.0, height)
        if (viewport.covered > 0) revealPointer()
    }

    private fun revealPointer() = viewport.reveal(session.cursorPosition, 56.0)

    // MARK: Touch

    private fun withModifiers(vararg events: InputEvent) {
        val keys = held
        session.send(keys.map { InputEvent.Key(it, true) } + events + keys.reversed().map { InputEvent.Key(it, false) })
        releaseArmed()
    }

    private fun unit(p: Vec?) = p?.let(viewport::unit) ?: session.cursorPosition

    private fun click(button: MouseButton, at: UnitPoint, count: Int = 1) =
        withModifiers(InputEvent.Button(button, true, count, at), InputEvent.Button(button, false, count, at))

    fun hold(button: MouseButton, down: Boolean) = session.send(InputEvent.Button(button, down, 1, session.cursorPosition))

    fun perform(actions: List<TouchAction>) = actions.forEach(::perform)

    /** How far a tap may miss, in the computer's points. */
    private val reach: Int get() = (16 / viewport.scale).coerceIn(8.0, 30.0).toInt()

    private val hasTouch get() = session.info.value?.touch == true

    private fun tap(p: Vec, count: Int) {
        onMark?.invoke(TouchMark.Tap(p))
        val at = viewport.unit(p)
        if (hasTouch) withModifiers(InputEvent.Tap(at, count, reach)) else click(MouseButton.Left, at, count)
    }

    val showsPointer: Boolean get() = pointerMode == PointerMode.Pointer || usesPointerDevice

    private fun perform(action: TouchAction) {
        when (action) {
            is TouchAction.Click -> {
                val at = action.at
                if (at != null && pointerMode == PointerMode.Touch) tap(at, action.count) else click(MouseButton.Left, unit(at), action.count)
            }
            is TouchAction.RightClick -> {
                onHaptic?.invoke(Haptic.Light)
                onMark?.invoke(TouchMark.Lift)
                click(MouseButton.Right, unit(action.at))
            }
            is TouchAction.Press -> session.send(InputEvent.Button(MouseButton.Left, true, 1, unit(action.at)))
            is TouchAction.Drag -> session.send(InputEvent.Move(viewport.unit(action.to)))
            TouchAction.Release -> {
                onMark?.invoke(TouchMark.Lift)
                session.send(InputEvent.Button(MouseButton.Left, false, 1, session.cursorPosition))
            }
            is TouchAction.MovePointer -> {
                val f = viewport.frame
                val from = session.cursorPosition
                if (f.width <= 0) return
                session.send(InputEvent.Move(UnitPoint(from.x + action.by.x / f.width, from.y + action.by.y / f.height)))
                // The picture follows the pointer when it nears an edge.
                viewport.reveal(session.cursorPosition, 70.0)
            }
            is TouchAction.ScrollBegan -> {
                action.at?.let { session.send(InputEvent.Move(viewport.unit(it))) }
                scroll(ScrollPhase.Began)
            }
            is TouchAction.SlideBegan -> {
                push = Push(viewport.unit(action.at))
                grab = false
                if (!viewport.overflows) openPush()
            }
            is TouchAction.Slide -> slide(action.by)
            is TouchAction.SlideEnded -> {
                val p = push ?: return
                push = null
                if (p.opened) scroll(ScrollPhase.Ended)
                coast(action.velocity, p.opened)
            }
            is TouchAction.Scroll -> scroll(ScrollPhase.Changed, action.by)
            is TouchAction.ScrollEnded -> {
                scroll(ScrollPhase.Ended)
                coast(action.velocity, true)
            }
            is TouchAction.Pan -> viewport.pan(action.by)
            is TouchAction.Zoom -> viewport.zoom(action.by, action.at)
            is TouchAction.ThreeFingerSwipe -> {
                onHaptic?.invoke(Haptic.Hold)
                session.perform(when (action.direction) {
                    SwipeDirection.Up -> SystemAction.missionControl
                    SwipeDirection.Down -> SystemAction.appWindows
                    SwipeDirection.Left -> SystemAction.spaceRight
                    SwipeDirection.Right -> SystemAction.spaceLeft
                })
            }
            TouchAction.ThreeFingerTap -> if (keyboard == null) openKeyboard() else closeKeyboard()
            TouchAction.Armed -> {
                onHaptic?.invoke(Haptic.Hold)
                onMark?.invoke(TouchMark.Hold)
            }
        }
    }

    private fun openPush() {
        val p = push ?: return
        p.opened = true
        if (hasTouch) session.send(InputEvent.Slide(p.at)) else session.send(InputEvent.Move(p.at), InputEvent.Scroll(0.0, 0.0, ScrollPhase.Began))
    }

    private fun slide(d: Vec) {
        val p = push ?: return
        val rest = if (p.opened) d else p.rule.slide(d, viewport)
        if (rest == Vec.ZERO) return
        if (!p.opened) openPush()
        scroll(ScrollPhase.Changed, rest)
    }

    /** The computer took hold of a slider or a window: a flick must not run on. */
    private fun grabbed() {
        onHaptic?.invoke(Haptic.Light)
        if (push != null) grab = true else momentum = null
    }

    private fun coast(velocity: Vec, scrolls: Boolean) {
        val held = grab
        grab = false
        momentum = (if (held) null else Momentum.of(velocity)) ?: return
        coastScrolls = scrolls
        if (scrolls) scroll(ScrollPhase.MomentumBegan)
    }

    /** Content follows the finger one to one, whatever the zoom. */
    private fun scroll(phase: ScrollPhase, d: Vec = Vec.ZERO) {
        val k = 1 / max(0.05, viewport.scale)
        session.send(InputEvent.Scroll(d.x * k, d.y * k, phase))
    }

    val isCoasting: Boolean get() = momentum != null

    fun stopMomentum() {
        if (momentum == null) return
        momentum = null
        if (coastScrolls) scroll(ScrollPhase.MomentumEnded)
    }

    /** Once per frame, with the seconds since the last one. */
    fun step(dt: Double) {
        val d = (momentum ?: return).step(dt)
        if (d == null) stopMomentum() else if (coastScrolls) scroll(ScrollPhase.MomentumChanged, d) else viewport.pan(d)
    }

    fun syncContentSize() {
        val display = session.displays.value.firstOrNull { it.id == session.currentDisplay.value }
        val size = display?.let { Size(it.width.toDouble(), it.height.toDouble()) } ?: session.videoSize.value
        if (size.width > 0 && size != viewport.content) {
            viewport.content = size
            viewport.center(session.cursorPosition)
        }
    }
}
