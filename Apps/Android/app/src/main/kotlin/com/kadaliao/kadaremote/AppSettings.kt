package com.kadaliao.kadaremote

import android.content.SharedPreferences
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import com.kadaliao.kadaremote.core.PointerMode
import com.kadaliao.kadaremote.core.RemoteSort
import kotlin.properties.ReadWriteProperty
import kotlin.reflect.KProperty

/** Choices that hold for every computer. */
class AppSettings(private val store: SharedPreferences) {
    var pointerMode by choice(PointerMode.Touch, PointerMode.entries)
    /** The keyboard comes and goes with the text field that was tapped. */
    var keyboardFollowsTaps by flag(true)
    var pointerSpeed by number(1f)
    var showsMouseButtons by flag(false)
    var syncsClipboard by flag(true)
    /** Whoever turned the phone upright last time gets that again. */
    var desktopPortrait by flag(false)
    /** Which keyboard comes up, by how the phone is held. */
    var wideKeyboard by choice(KeyboardTab.Full, KeyboardTab.entries)
    var tallKeyboard by choice(KeyboardTab.Text, KeyboardTab.entries)
    /** Distance from the top as a share of the height, and which edge the ball sticks to. */
    var ballHeight by number(0.32f)
    var ballOnRight by flag(true)
    var fileSort by choice(RemoteSort.Recent, RemoteSort.entries)
    var terminalFont by number(13f)

    private fun flag(usual: Boolean) = kept({ getBoolean(it, usual) }) { key, v -> putBoolean(key, v) }
    private fun number(usual: Float) = kept({ getFloat(it, usual) }) { key, v -> putFloat(key, v) }
    private fun <T : Enum<T>> choice(usual: T, all: List<T>) =
        kept({ key -> getString(key, null)?.let { name -> all.firstOrNull { it.name == name } } ?: usual }) { key, v -> putString(key, v.name) }

    /** Read once, then watched by whatever screen shows it. */
    private fun <T> kept(read: SharedPreferences.(String) -> T, write: SharedPreferences.Editor.(String, T) -> Unit) =
        object : ReadWriteProperty<AppSettings, T> {
            private var known = false
            private var value by mutableStateOf<T?>(null)

            @Suppress("UNCHECKED_CAST")
            override fun getValue(thisRef: AppSettings, property: KProperty<*>): T {
                if (!known) { known = true; value = store.read(property.name) }
                return value as T
            }

            override fun setValue(thisRef: AppSettings, property: KProperty<*>, value: T) {
                known = true
                this.value = value
                store.edit { write(property.name, value) }
            }
        }
}

enum class KeyboardTab(val title: String) { Text("输入法"), Shortcuts("快捷键"), Full("电脑键盘") }
