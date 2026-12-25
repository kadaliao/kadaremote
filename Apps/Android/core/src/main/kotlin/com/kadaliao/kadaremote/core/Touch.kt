package com.kadaliao.kadaremote.core

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

enum class PointerMode(val title: String) {
    /** Fingers act on what is under them, as in any app on the phone. */
    Touch("触屏"),
    /** The screen works as a trackpad for a visible pointer. */
    Pointer("触控板"),
}

enum class SwipeDirection { Up, Down, Left, Right }

/** What a touch sequence means. Positions are in view coordinates; null means "where the pointer is". */
sealed interface TouchAction {
    data class Click(val at: Vec?, val count: Int) : TouchAction
    data class RightClick(val at: Vec?) : TouchAction
    data class Press(val at: Vec?) : TouchAction
    /** While pressed in touch mode; in pointer mode the pointer moves instead. */
    data class Drag(val to: Vec) : TouchAction
    data object Release : TouchAction
    data class MovePointer(val by: Vec) : TouchAction
    /** Touch mode: one finger pushes what is under it. */
    data class SlideBegan(val at: Vec) : TouchAction
    data class Slide(val by: Vec) : TouchAction
    data class SlideEnded(val velocity: Vec) : TouchAction
    /** Two fingers scroll. [at] is where they started, so the right window receives it. */
    data class ScrollBegan(val at: Vec?) : TouchAction
    data class Scroll(val by: Vec) : TouchAction
    data class ScrollEnded(val velocity: Vec) : TouchAction
    data class Pan(val by: Vec) : TouchAction
    data class Zoom(val by: Double, val at: Vec) : TouchAction
    data class ThreeFingerSwipe(val direction: SwipeDirection) : TouchAction
    data object ThreeFingerTap : TouchAction
    /** The long press took hold; time for a haptic tick. */
    data object Armed : TouchAction
}

/**
 * Turns raw touches into mouse actions. Time comes in as a parameter, in seconds, so the
 * feel of every gesture is covered by tests.
 */
class TouchInterpreter {
    var mode = PointerMode.Touch
    /** Pointer speed, 1 is normal. */
    var speed = 1.0

    private enum class State {
        Idle,
        /** One finger down, nothing decided. */
        Pending,
        Armed, Dragging,
        /** One finger pushes content (touch) or moves the pointer. */
        Sliding,
        TwoPending, Scrolling, Pinching, ThreePending,
        /** Meaning already delivered; wait for all fingers to lift. */
        Spent,
    }

    private class Finger(val start: Vec, var last: Vec)
    private class Tap(val time: Double, val at: Vec, val count: Int)

    private var state = State.Idle
    /** In the order they came down. */
    private val fingers = LinkedHashMap<Int, Finger>()
    private var began = 0.0
    private var lastTap: Tap? = null
    private var continuesTap = false
    private var spread = 0.0
    private var startSpread = 0.0
    private var centre = Vec.ZERO
    private var startCentre = Vec.ZERO
    private val samples = ArrayDeque<Pair<Double, Vec>>()

    /** The time at which [tick] should be called if nothing else happens. */
    val deadline: Double? get() = if (state == State.Pending) began + LONG_PRESS else null

    private val first get() = fingers.values.firstOrNull()
    private val points get() = fingers.values.map { it.last }
    private val midpoint get() = points.let { p -> if (p.isEmpty()) Vec.ZERO else p.reduce(Vec::plus) * (1.0 / p.size) }
    private val place get() = if (mode == PointerMode.Touch) first?.start else null

    private fun note(delta: Vec, now: Double) {
        samples += now to delta
        samples.removeAll { now - it.first > 0.1 }
    }

    private fun velocity(now: Double): Vec {
        val recent = samples.filter { now - it.first <= 0.1 }
        // A finger that rested before lifting throws nothing.
        if (recent.size < 2 || now - recent.last().first >= 0.05) return Vec.ZERO
        return recent.map { it.second }.reduce(Vec::plus) * (1 / max(0.016, now - recent[0].first))
    }

    fun began(id: Int, at: Vec, now: Double): List<TouchAction> {
        fingers[id] = Finger(at, at)
        val count = fingers.size
        when {
            count == 1 -> {
                state = State.Pending
                began = now
                samples.clear()
                continuesTap = lastTap?.let { now - it.time < DOUBLE_TAP && (mode == PointerMode.Pointer || (it.at - at).length < DOUBLE_TAP_DISTANCE) } ?: false
            }
            count == 2 && (state == State.Pending || state == State.Sliding) -> {
                val out = if (state == State.Sliding) endSlide(Vec.ZERO) else emptyList()
                state = State.TwoPending
                samples.clear()
                val p = points
                startSpread = (p[0] - p[1]).length
                spread = startSpread
                startCentre = midpoint
                centre = startCentre
                return out
            }
            count == 3 && (state == State.TwoPending || state == State.Pending) -> {
                state = State.ThreePending
                startCentre = midpoint
            }
            state == State.Dragging -> {}  // A resting palm must not end a drag.
            state == State.Scrolling -> {
                state = State.Spent
                return listOf(TouchAction.ScrollEnded(Vec.ZERO))
            }
            else -> state = State.Spent
        }
        return emptyList()
    }

    /** Fires the long press once its time has come. */
    fun tick(now: Double): List<TouchAction> {
        if (state != State.Pending || now - began < LONG_PRESS - 0.005) return emptyList()
        state = State.Armed
        return listOf(TouchAction.Armed)
    }

    /** All moves of one frame together, so two fingers are judged as a pair. */
    fun moved(moves: List<Pair<Int, Vec>>, now: Double): List<TouchAction> {
        val lead = first ?: return emptyList()
        val before = lead.last
        for ((id, to) in moves) fingers[id]?.last = to
        val step = lead.last - before

        when (state) {
            State.Pending -> {
                if ((lead.last - lead.start).length <= SLOP) return emptyList()
                if (mode == PointerMode.Pointer && continuesTap) {
                    // Tap, then touch again and move: drag, as on a trackpad.
                    state = State.Dragging
                    lastTap = null
                    return listOf(TouchAction.Press(null), TouchAction.MovePointer(accelerate(step, now)))
                }
                lastTap = null
                state = State.Sliding
                samples.clear()
                val slide = slide(step, now)
                return if (mode == PointerMode.Touch) listOf(TouchAction.SlideBegan(lead.start)) + slide else slide
            }
            State.Sliding -> return slide(step, now)
            State.Armed -> {
                if ((lead.last - lead.start).length <= SLOP / 2) return emptyList()
                state = State.Dragging
                return listOf(TouchAction.Press(place)) + dragStep(lead.last, step, now)
            }
            State.Dragging -> return dragStep(lead.last, step, now)
            State.TwoPending -> {
                val p = points
                if (p.size < 2) return emptyList()
                spread = (p[0] - p[1]).length
                centre = midpoint
                val stretched = abs(spread - startSpread)
                val travelled = (centre - startCentre).length
                if (stretched > 14 && stretched > travelled) {
                    state = State.Pinching
                } else if (travelled > SLOP) {
                    state = State.Scrolling
                    lastTap = null
                    return listOf(TouchAction.ScrollBegan(if (mode == PointerMode.Touch) startCentre else null))
                }
                return emptyList()
            }
            State.Scrolling -> {
                val c = midpoint
                val d = c - centre
                centre = c
                if (d == Vec.ZERO) return emptyList()
                note(d, now)
                return listOf(TouchAction.Scroll(d))
            }
            State.Pinching -> {
                val p = points
                if (p.size < 2) return emptyList()
                val s = (p[0] - p[1]).length
                val c = midpoint
                val out = ArrayList<TouchAction>()
                if (s > 20 && spread > 20 && s != spread) out += TouchAction.Zoom(s / spread, c)
                if (c != centre) out += TouchAction.Pan(c - centre)
                spread = s
                centre = c
                return out
            }
            State.ThreePending -> {
                val d = midpoint - startCentre
                if (max(abs(d.x), abs(d.y)) <= 40) return emptyList()
                state = State.Spent
                return listOf(TouchAction.ThreeFingerSwipe(
                    if (abs(d.x) > abs(d.y)) { if (d.x > 0) SwipeDirection.Right else SwipeDirection.Left }
                    else if (d.y > 0) SwipeDirection.Down else SwipeDirection.Up))
            }
            State.Idle, State.Spent -> return emptyList()
        }
    }

    fun ended(id: Int, now: Double): List<TouchAction> {
        val finger = fingers[id] ?: return emptyList()
        val out = lift(finger, now)
        fingers.remove(id)
        if (fingers.isEmpty()) state = State.Idle
        return out
    }

    private fun lift(finger: Finger, now: Double): List<TouchAction> {
        val was = state
        if (was != State.Pending && was != State.Dragging) state = State.Spent
        return when (was) {
            State.Pending -> {
                val before = lastTap?.takeIf { continuesTap }
                val count = (before?.count ?: 0) + 1
                // The repeat lands exactly where the first tap did, or it would not count as a double click.
                val at = before?.at ?: finger.start
                lastTap = Tap(now, at, count)
                listOf(TouchAction.Click(if (mode == PointerMode.Touch) at else null, min(count, 3)))
            }
            State.Armed -> listOf(TouchAction.RightClick(place))
            State.Dragging -> if (finger !== first) emptyList() else { state = State.Spent; listOf(TouchAction.Release) }
            State.Sliding -> endSlide(velocity(now))
            State.TwoPending -> if (now - began < 0.4) listOf(TouchAction.RightClick(if (mode == PointerMode.Touch) startCentre else null)) else emptyList()
            State.Scrolling -> listOf(TouchAction.ScrollEnded(velocity(now)))
            State.ThreePending -> if (now - began < 0.4) listOf(TouchAction.ThreeFingerTap) else emptyList()
            State.Pinching, State.Idle, State.Spent -> emptyList()
        }
    }

    fun cancelled(): List<TouchAction> {
        val was = state
        state = State.Idle
        fingers.clear()
        lastTap = null
        return when (was) {
            State.Dragging -> listOf(TouchAction.Release)
            State.Scrolling -> listOf(TouchAction.ScrollEnded(Vec.ZERO))
            State.Sliding -> endSlide(Vec.ZERO)
            else -> emptyList()
        }
    }

    private fun slide(step: Vec, now: Double): List<TouchAction> {
        if (step == Vec.ZERO) return emptyList()
        note(step, now)
        return listOf(if (mode == PointerMode.Touch) TouchAction.Slide(step) else TouchAction.MovePointer(accelerate(step, now)))
    }

    private fun endSlide(velocity: Vec) = if (mode == PointerMode.Touch) listOf(TouchAction.SlideEnded(velocity)) else emptyList()

    private fun dragStep(at: Vec, step: Vec, now: Double): List<TouchAction> {
        if (step == Vec.ZERO) return emptyList()
        if (mode == PointerMode.Touch) return listOf(TouchAction.Drag(at))
        note(step, now)
        return listOf(TouchAction.MovePointer(accelerate(step, now)))
    }

    /** Slow movement is precise, fast movement covers the screen. */
    private fun accelerate(step: Vec, now: Double): Vec {
        val pace = velocity(now).length
        return step * (speed * (0.9 + 1.9 * ((pace - 40) / 900).coerceIn(0.0, 1.0)))
    }

    private companion object {
        const val SLOP = 9.0
        const val LONG_PRESS = 0.38
        const val DOUBLE_TAP = 0.32
        const val DOUBLE_TAP_DISTANCE = 36.0
    }
}
