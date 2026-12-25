package com.kadaliao.kadaremote.desktop

import android.view.KeyEvent
import com.kadaliao.kadaremote.core.Keys

/** What a key of an attached keyboard is called on the wire. */
object HardwareKeys {
    /**
     * By position, as Linux numbers them, so that the computer's own keyboard layout decides
     * about the letters. Index 1 is escape; 0 stands for keys a Mac does not have.
     */
    private val positions = intArrayOf(
        0, 0x29, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2D, 0x2E, 0x2A, 0x2B,  // esc 1…0 - = delete tab
        0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C, 0x12, 0x13, 0x2F, 0x30, 0x28, 0xE0, 0x04, 0x16,  // q…p [ ] return control a s
        0x07, 0x09, 0x0A, 0x0B, 0x0D, 0x0E, 0x0F, 0x33, 0x34, 0x35, 0xE1, 0x31, 0x1D, 0x1B, 0x06, 0x19,  // d…l ; ' ` shift \ z x c v
        0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0xE5, 0x55, 0xE2, 0x2C, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E,  // b n m , . / shift * option space caps F1…F5
        0x3F, 0x40, 0x41, 0x42, 0x43, 0x53, 0x47, 0x5F, 0x60, 0x61, 0x56, 0x5C, 0x5D, 0x5E, 0x57, 0x59,  // F6…F10 num scroll 7 8 9 - 4 5 6 + 1
        0x5A, 0x5B, 0x62, 0x63, 0, 0, 0x64, 0x44, 0x45, 0, 0, 0, 0, 0, 0, 0,  // 2 3 0 . § F11 F12
        0x58, 0xE4, 0x54, 0, 0xE6, 0, 0x4A, 0x52, 0x4B, 0x50, 0x4F, 0x4D, 0x51, 0x4E, 0x49, 0x4C,  // enter control / option home ↑ ⇞ ← → end ↓ ⇟ insert ⌦
    )
    private const val LEFT_META = 125
    private const val RIGHT_META = 126

    /** Keys that something other than a keyboard may send, without a position. */
    private val named = mapOf(
        KeyEvent.KEYCODE_ENTER to Keys.RETURN, KeyEvent.KEYCODE_NUMPAD_ENTER to 0x58, KeyEvent.KEYCODE_DEL to Keys.DELETE, KeyEvent.KEYCODE_FORWARD_DEL to Keys.FORWARD_DELETE,
        KeyEvent.KEYCODE_TAB to Keys.TAB, KeyEvent.KEYCODE_ESCAPE to Keys.ESCAPE, KeyEvent.KEYCODE_SPACE to Keys.SPACE,
        KeyEvent.KEYCODE_DPAD_LEFT to Keys.LEFT, KeyEvent.KEYCODE_DPAD_RIGHT to Keys.RIGHT, KeyEvent.KEYCODE_DPAD_UP to Keys.UP, KeyEvent.KEYCODE_DPAD_DOWN to Keys.DOWN,
        KeyEvent.KEYCODE_PAGE_UP to Keys.PAGE_UP, KeyEvent.KEYCODE_PAGE_DOWN to Keys.PAGE_DOWN, KeyEvent.KEYCODE_MOVE_HOME to Keys.HOME, KeyEvent.KEYCODE_MOVE_END to Keys.END,
        KeyEvent.KEYCODE_CTRL_LEFT to Keys.LEFT_CONTROL, KeyEvent.KEYCODE_SHIFT_LEFT to Keys.LEFT_SHIFT, KeyEvent.KEYCODE_ALT_LEFT to Keys.LEFT_OPTION, KeyEvent.KEYCODE_META_LEFT to Keys.LEFT_COMMAND,
    ) + (1..12).associate { KeyEvent.KEYCODE_F1 + it - 1 to Keys.function(it) }

    fun usage(event: KeyEvent): Int? {
        // These belong to this device wherever they sit.
        when (event.keyCode) {
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_HOME, KeyEvent.KEYCODE_POWER, KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOLUME_DOWN, KeyEvent.KEYCODE_VOLUME_MUTE -> return null
        }
        return when (val code = event.scanCode) {
            LEFT_META -> Keys.LEFT_COMMAND
            RIGHT_META -> 0xE7
            in 1..<positions.size -> positions[code].takeIf { it != 0 }
            else -> named[event.keyCode] ?: event.getUnicodeChar(0).takeIf { it in 1..126 }?.let { Keys.stroke(it.toChar())?.usage }
        }
    }
}
