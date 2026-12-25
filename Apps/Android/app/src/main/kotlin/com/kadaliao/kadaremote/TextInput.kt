package com.kadaliao.kadaremote

import android.text.InputType
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo

/** Receives what an input method produces. */
interface Typist {
    /** Letters that are not committed yet; empty when there are none any more. */
    var composing: String
    fun type(text: String)
    fun enter()
    fun delete(before: Int, after: Int)
    /** False for keys that belong to this device. */
    fun key(event: KeyEvent): Boolean
}

/**
 * Where the input method types, so that every one of them and dictation works. There is
 * no text here: it leaves as soon as it is committed.
 */
class TextInput(view: View, private val typist: Typist) : BaseInputConnection(view, true) {
    private fun commit(text: String) {
        typist.composing = ""
        text.split('\n').forEachIndexed { i, line ->
            if (i > 0) typist.enter()
            if (line.isNotEmpty()) typist.type(line)
        }
    }

    override fun setComposingText(text: CharSequence?, newCursorPosition: Int): Boolean {
        typist.composing = text?.toString().orEmpty()
        return true
    }

    override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
        commit(text?.toString().orEmpty())
        return true
    }

    override fun finishComposingText(): Boolean {
        if (typist.composing.isNotEmpty()) commit(typist.composing)
        return true
    }

    override fun deleteSurroundingText(before: Int, after: Int): Boolean {
        typist.delete(before.coerceIn(0, 200), after.coerceIn(0, 200))
        return true
    }

    override fun deleteSurroundingTextInCodePoints(before: Int, after: Int) = deleteSurroundingText(before, after)
    override fun sendKeyEvent(event: KeyEvent) = event.action != KeyEvent.ACTION_DOWN || typist.key(event) || super.sendKeyEvent(event)

    override fun performEditorAction(action: Int): Boolean {
        typist.enter()
        return true
    }

    // An input method that sees nothing here sends delete as a key, which is what is wanted.
    override fun getTextBeforeCursor(length: Int, flags: Int): CharSequence = ""
    override fun getTextAfterCursor(length: Int, flags: Int): CharSequence = ""
    override fun getSelectedText(flags: Int): CharSequence? = null
    override fun getCursorCapsMode(reqModes: Int) = 0

    companion object {
        fun describe(info: EditorInfo) {
            // Not a password field, although passwords are typed here: input methods for Chinese refuse to work in those.
            info.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            info.imeOptions = EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI or
                EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_FLAG_NO_ENTER_ACTION
            info.initialSelStart = 0
            info.initialSelEnd = 0
        }
    }
}
