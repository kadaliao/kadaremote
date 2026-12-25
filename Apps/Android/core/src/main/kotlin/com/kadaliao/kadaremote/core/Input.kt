package com.kadaliao.kadaremote.core

import java.text.BreakIterator
import kotlin.math.roundToInt

enum class MouseButton { Left, Right, Middle }

enum class ScrollPhase { None, Began, Changed, Ended, MomentumBegan, MomentumChanged, MomentumEnded }

/** Position on the shared display, 0…1 on both axes. */
class UnitPoint private constructor(val x: Double, val y: Double, @Suppress("unused") private val checked: Unit) {
    constructor(x: Double, y: Double) : this(x.coerceIn(0.0, 1.0), y.coerceIn(0.0, 1.0), Unit)

    override fun equals(other: Any?) = other is UnitPoint && other.x == x && other.y == y
    override fun hashCode() = x.hashCode() * 31 + y.hashCode()
    override fun toString() = "($x, $y)"
}

sealed interface InputEvent {
    data class Move(val to: UnitPoint) : InputEvent
    data class Button(val button: MouseButton, val down: Boolean, val clicks: Int, val at: UnitPoint) : InputEvent
    /** Points, positive y scrolls content down (finger moves down). */
    data class Scroll(val dx: Double, val dy: Double, val phase: ScrollPhase) : InputEvent
    /** USB HID keyboard usage. */
    data class Key(val usage: Int, val down: Boolean) : InputEvent
    data class Text(val text: String) : InputEvent
    data object ReleaseAll : InputEvent
    /** A finger tapped here. The host picks the control that was meant within [reach] points. */
    data class Tap(val at: UnitPoint, val clicks: Int, val reach: Int) : InputEvent
    /**
     * A finger starts to slide here; [Scroll] events follow. The host scrolls, or drags when
     * the finger is on something that is made to be moved.
     */
    data class Slide(val at: UnitPoint) : InputEvent

    companion object {
        private const val MAX_TEXT_BYTES = 240

        /** Splits long text at character boundaries so each piece fits one event. */
        fun text(text: String): List<InputEvent> {
            val out = ArrayList<InputEvent>()
            val piece = StringBuilder()
            var bytes = 0
            fun flush() { if (piece.isNotEmpty()) out += Text(piece.toString()); piece.clear(); bytes = 0 }
            fun add(part: String) {
                val size = part.encodeToByteArray().size
                if (bytes + size > MAX_TEXT_BYTES) flush()
                piece.append(part)
                bytes += size
            }
            val characters = BreakIterator.getCharacterInstance().apply { setText(text) }
            var from = 0
            while (true) {
                val to = characters.next()
                if (to == BreakIterator.DONE) break
                val character = text.substring(from, to)
                // Something this long is no character anyone typed; it may be cut between code points.
                if (character.encodeToByteArray().size <= MAX_TEXT_BYTES) add(character)
                else character.codePoints().forEach { add(String(Character.toChars(it))) }
                from = to
            }
            flush()
            return out
        }
    }
}

internal fun InputEvent.encode(w: ByteWriter) {
    fun point(p: UnitPoint) { w.u16((p.x * 65535).roundToInt()); w.u16((p.y * 65535).roundToInt()) }
    /** Tenths of a point. */
    fun tenths(v: Double) = w.u16((v * 10).roundToInt().coerceIn(-32768, 32767))
    when (this) {
        is InputEvent.Move -> { w.u8(1); point(to) }
        is InputEvent.Button -> { w.u8(2); w.u8(button.ordinal); w.u8(if (down) 1 else 0); w.u8(clicks); point(at) }
        is InputEvent.Scroll -> { w.u8(3); tenths(dx); tenths(dy); w.u8(phase.ordinal) }
        is InputEvent.Key -> { w.u8(4); w.u16(usage); w.u8(if (down) 1 else 0) }
        is InputEvent.Text -> { val utf8 = text.encodeToByteArray(); w.u8(5); w.u8(utf8.size); w.bytes(utf8) }
        InputEvent.ReleaseAll -> w.u8(7)
        is InputEvent.Tap -> { w.u8(8); point(at); w.u8(clicks); w.u8(reach) }
        is InputEvent.Slide -> { w.u8(9); point(at) }
    }
}

/**
 * Makes input reliable and ordered over datagrams: each packet repeats every event the
 * host has not acknowledged, so the next packet repairs a lost one.
 */
internal class InputSender {
    private class Pending(val seq: Int, var event: InputEvent)

    private val pending = ArrayDeque<Pending>()
    private var nextSeq = 1
    private var sentUpTo = 0
    private var lastSend = 0L

    val isIdle: Boolean get() = pending.isEmpty()
    private val hasUnsent: Boolean get() = pending.lastOrNull()?.let { seqDiff(it.seq, sentUpTo) > 0 } ?: false

    fun push(event: InputEvent) {
        val last = pending.lastOrNull()
        // A move that has not left yet is replaced by a newer one.
        if (event is InputEvent.Move && last?.event is InputEvent.Move && seqDiff(last.seq, sentUpTo) > 0) last.event = event
        else pending += Pending(nextSeq++, event)
    }

    fun acknowledge(seq: Int) {
        while (pending.isNotEmpty() && seqDiff(seq, pending.first().seq) >= 0) pending.removeFirst()
    }

    /** Payload to send now, or null when nothing is new and the last send may still be answered. */
    fun packet(now: Long, retransmitAfter: Long): ByteArray? {
        val first = pending.firstOrNull() ?: return null
        if (!hasUnsent && now - lastSend < retransmitAfter) return null
        val body = ByteWriter(256)
        var count = 0
        for (p in pending) {
            if (count == 255 || body.size >= Wire.MAX_DATAGRAM - 300) break
            p.event.encode(body)
            count++
            if (seqDiff(p.seq, sentUpTo) > 0) sentUpTo = p.seq
        }
        lastSend = now
        return ByteWriter(body.size + 5).run { u32(first.seq); u8(count); bytes(body.toByteArray()); toByteArray() }
    }
}

/** USB HID keyboard usages, which is what goes over the wire. */
object Keys {
    const val LEFT_CONTROL = 0xE0
    const val LEFT_SHIFT = 0xE1
    const val LEFT_OPTION = 0xE2
    const val LEFT_COMMAND = 0xE3
    const val RETURN = 0x28
    const val ESCAPE = 0x29
    const val DELETE = 0x2A
    const val TAB = 0x2B
    const val SPACE = 0x2C
    const val CAPS_LOCK = 0x39
    const val HOME = 0x4A
    const val PAGE_UP = 0x4B
    const val FORWARD_DELETE = 0x4C
    const val END = 0x4D
    const val PAGE_DOWN = 0x4E
    const val RIGHT = 0x4F
    const val LEFT = 0x50
    const val DOWN = 0x51
    const val UP = 0x52
    fun function(n: Int) = 0x3A + n - 1

    class Stroke(val usage: Int, val shift: Boolean)

    private const val PLAIN = "-=[]\\;'`,./"
    private const val SHIFTED = "_+{}|:\"~<>?"
    private val punctuation = intArrayOf(0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38)

    /** Key and shift state that type an ASCII character on a US layout. */
    fun stroke(c: Char): Stroke? = when (c) {
        in 'a'..'z' -> Stroke(c - 'a' + 0x04, false)
        in 'A'..'Z' -> Stroke(c - 'A' + 0x04, true)
        in '1'..'9' -> Stroke(c - '1' + 0x1E, false)
        '0' -> Stroke(0x27, false)
        '\n', '\r' -> Stroke(RETURN, false)
        '\t' -> Stroke(TAB, false)
        ' ' -> Stroke(SPACE, false)
        in PLAIN -> Stroke(punctuation[PLAIN.indexOf(c)], false)
        in SHIFTED -> Stroke(punctuation[SHIFTED.indexOf(c)], true)
        in "!@#$%^&*()" -> Stroke(0x1E + "!@#$%^&*()".indexOf(c), true)
        else -> null
    }
}
