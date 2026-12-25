package com.kadaliao.kadaremote.terminal

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.view.KeyEvent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.kadaliao.kadaremote.Typist
import com.kadaliao.kadaremote.core.RemoteTerminal
import com.termux.terminal.KeyHandler
import com.termux.terminal.TerminalColors
import com.termux.terminal.TerminalEmulator
import com.termux.terminal.TerminalOutput
import com.termux.terminal.TextStyle

/** Connects Termux's emulator, which keeps the screen, with a shell on another computer. Lengths are in pixels. */
class TerminalBridge(private val context: Context, val terminal: RemoteTerminal, val name: String, val deviceID: String) : TerminalOutput(), Typist {
    var title by mutableStateOf("")
        private set
    /** The next letter counts as pressed together with ⌃. */
    var control by mutableStateOf(false)
    override var composing = ""
        set(value) { field = value; onChange?.invoke() }

    /** There once the view knows how many characters fit. */
    var emulator: TerminalEmulator? = null
        private set
    var onChange: (() -> Unit)? = null
    private var showsOld = false

    init {
        palette.copyInto(TerminalColors.COLOR_SCHEME.mDefaultColors)
        TerminalColors.COLOR_SCHEME.mDefaultColors.let {
            it[TextStyle.COLOR_INDEX_FOREGROUND] = 0xFFEBEBEB.toInt()
            it[TextStyle.COLOR_INDEX_BACKGROUND] = 0xFF000000.toInt()
            it[TextStyle.COLOR_INDEX_CURSOR] = 0xFFEBEBEB.toInt()
        }
        terminal.onOutput = ::show
        // Reset, and forget what has scrolled away.
        terminal.onReset = { show("\u001bc\u001b[3J".encodeToByteArray(), true) }
    }

    fun close() {
        onChange = null
        terminal.close()
    }

    fun resize(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        if (columns < 2 || rows < 2) return
        val known = emulator
        if (known == null) {
            emulator = TerminalEmulator(this, columns, rows, cellWidth, cellHeight, 5_000, null)
            terminal.start(columns, rows)
        } else if (known.mColumns != columns || known.mRows != rows) {
            known.resize(columns, rows, cellWidth, cellHeight)
            terminal.resize(columns, rows)
        }
    }

    private fun show(data: ByteArray, old: Boolean) {
        showsOld = old
        emulator?.append(data, data.size)
        showsOld = false
        onChange?.invoke()
    }

    // MARK: From the emulator

    /** Both what is typed and the answers to questions a program asks the terminal. */
    override fun write(data: ByteArray, offset: Int, count: Int) { if (!showsOld) terminal.send(data.copyOfRange(offset, offset + count)) }
    override fun titleChanged(old: String?, new: String?) { title = new.orEmpty() }

    /** Programs may put something on this device's clipboard, but not read it. */
    override fun onCopyTextToClipboard(text: String?) { if (!showsOld && text != null) copy(text) }
    override fun onPasteTextFromClipboard() {}
    override fun onBell() {}
    override fun onColorsChanged() { onChange?.invoke() }

    // MARK: Clipboard

    private val clipboard get() = context.getSystemService(ClipboardManager::class.java)

    fun copy(text: String) = clipboard.setPrimaryClip(ClipData.newPlainText("KadaRemote", text))

    fun paste() {
        val text = clipboard.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(context)?.toString() ?: return
        emulator?.paste(text)
    }

    // MARK: Keys

    fun press(text: String) = write(text)

    /** One of Android's key codes; what it sends depends on the program that is running. */
    fun press(key: Int, modifiers: Int = 0): Boolean {
        val e = emulator ?: return false
        write(KeyHandler.getCode(key, modifiers, e.isCursorKeysApplicationMode, e.isKeypadApplicationMode) ?: return false)
        return true
    }

    override fun type(text: String) = text.codePoints().forEach { put(it, false) }
    override fun enter() { press(KeyEvent.KEYCODE_ENTER) }

    override fun delete(before: Int, after: Int) {
        repeat(before) { press(KeyEvent.KEYCODE_DEL) }
        repeat(after) { press(KeyEvent.KEYCODE_FORWARD_DEL) }
    }

    override fun key(event: KeyEvent): Boolean {
        when (event.keyCode) { KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOLUME_DOWN, KeyEvent.KEYCODE_VOLUME_MUTE -> return false }
        if (event.isCtrlPressed) control = true
        var modifiers = 0
        if (control) modifiers = modifiers or KeyHandler.KEYMOD_CTRL
        if (event.isAltPressed) modifiers = modifiers or KeyHandler.KEYMOD_ALT
        if (event.isShiftPressed) modifiers = modifiers or KeyHandler.KEYMOD_SHIFT
        if (press(event.keyCode, modifiers)) { control = false; return true }
        val held = KeyEvent.META_CTRL_MASK or KeyEvent.META_ALT_MASK or KeyEvent.META_META_MASK
        val c = event.getUnicodeChar(event.metaState and held.inv())
        // Modifiers on their own, and accents that wait for their letter.
        if (c <= 0) return false
        put(c, event.isAltPressed)
        return true
    }

    private fun put(c: Int, alt: Boolean) {
        val code = if (control) controlled(c) else c
        control = false
        press((if (alt) "\u001b" else "") + String(Character.toChars(code)))
    }

    private fun controlled(c: Int): Int = when (val ch = c.toChar()) {
        in 'a'..'z' -> ch - 'a' + 1
        in 'A'..'Z' -> ch - 'A' + 1
        ' ', '@', '2' -> 0
        '[', '3' -> 27
        '\\', '4' -> 28
        ']', '5' -> 29
        '^', '6' -> 30
        '_', '/', '7' -> 31
        '?', '8' -> 127
        else -> c
    }

    private companion object {
        /** The sixteen named colours. The usual blue can hardly be read on black. */
        val palette = intArrayOf(
            0x26282B, 0xFF6B60, 0x7AD97A, 0xE8C95A, 0x6EA8FE, 0xD590F0, 0x5FD3D8, 0xD8D8D8,
            0x7D8087, 0xFF8D85, 0xA0EBA0, 0xF6DE85, 0x9CC4FF, 0xE5B3F8, 0x90E6EA, 0xFFFFFF,
        ).map { it or (0xFF shl 24) }.toIntArray()
    }
}
