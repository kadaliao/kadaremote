package com.kadaliao.kadaremote.core

import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

/** A point or a distance in the view, in dp. */
data class Vec(val x: Double, val y: Double) {
    operator fun plus(o: Vec) = Vec(x + o.x, y + o.y)
    operator fun minus(o: Vec) = Vec(x - o.x, y - o.y)
    operator fun times(k: Double) = Vec(x * k, y * k)
    val length: Double get() = hypot(x, y)

    companion object { val ZERO = Vec(0.0, 0.0) }
}

data class Size(val width: Double, val height: Double) {
    val isEmpty: Boolean get() = width <= 0 || height <= 0

    companion object { val ZERO = Size(0.0, 0.0) }
}

data class Box(val x: Double, val y: Double, val width: Double, val height: Double) {
    val maxX: Double get() = x + width
    val maxY: Double get() = y + height
    val midX: Double get() = x + width / 2
    val midY: Double get() = y + height / 2

    companion object { val ZERO = Box(0.0, 0.0, 0.0, 0.0) }
}

/** Where the remote picture sits in the view: fit, zoom and pan. */
class Viewport {
    /** Area the picture may use, in view coordinates. */
    var area = Box.ZERO
        set(value) { if (value != field) { field = value; clamp() } }

    /** Height at the bottom of [area] that a keyboard covers. The picture keeps its size and can be moved up instead of shrinking. */
    var covered = 0.0
        set(value) { field = value; clamp() }

    /** Size of the remote display in its own points. */
    var content = Size.ZERO
        set(value) { if (value != field) { field = value; reset() } }

    var zoom = 1.0
        private set

    /** Zoom 1 fills the area and what doesn't fit is reached by moving the picture; otherwise zoom 1 shows all of it. */
    var fills = false
        set(value) { if (value != field) { field = value; reset() } }

    /** Displacement of the picture's centre from the centre of [area]. */
    private var offset = Vec.ZERO

    private val isReady get() = !content.isEmpty && area.width > 0 && area.height > 0

    /** View points per remote point at zoom 1. */
    private val base: Double
        get() {
            if (!isReady) return 1.0
            val x = area.width / content.width
            val y = area.height / content.height
            return if (fills) max(x, y) else min(x, y)
        }

    /** The zoom at which the whole picture is visible. */
    private val minZoom: Double
        get() = if (fills && isReady) min(area.width / content.width, area.height / content.height) / base else 1.0

    val scale: Double get() = base * zoom
    private val size: Size get() = Size(content.width * scale, content.height * scale)
    private val visible: Box get() = Box(area.x, area.y, area.width, max(1.0, area.height - covered))

    val frame: Box
        get() = size.let { Box(area.midX + offset.x - it.width / 2, area.midY + offset.y - it.height / 2, it.width, it.height) }

    fun unit(p: Vec): UnitPoint {
        val f = frame
        return if (f.width > 0 && f.height > 0) UnitPoint((p.x - f.x) / f.width, (p.y - f.y) / f.height) else UnitPoint(0.5, 0.5)
    }

    fun point(u: UnitPoint): Vec = frame.let { Vec(it.x + u.x * it.width, it.y + u.y * it.height) }

    /** Part of the picture lies outside the visible area, so there is something to move. */
    val overflows: Boolean get() = size.width > visible.width + 1 || size.height > visible.height + 1

    /** Returns what was left over because an edge was reached. */
    fun pan(d: Vec): Vec {
        val before = offset
        offset += d
        clamp()
        return d - (offset - before)
    }

    /** Zooms while the content under [anchor] stays put. */
    fun zoom(factor: Double, anchor: Vec) {
        val before = frame
        val new = min(max(zoom * factor, minZoom), MAX_ZOOM)
        val ratio = new / zoom
        if (ratio == 1.0 || before.width <= 0) return
        zoom = new
        offset = Vec(anchor.x + (before.midX - anchor.x) * ratio - area.midX, anchor.y + (before.midY - anchor.y) * ratio - area.midY)
        clamp()
    }

    fun reset() {
        zoom = 1.0
        offset = Vec.ZERO
        clamp()
    }

    /** Puts a remote position in the middle, as far as the edges allow. */
    fun center(on: UnitPoint) {
        val p = point(on)
        pan(Vec(visible.midX - p.x, visible.midY - p.y))
    }

    /** Moves just enough to bring a remote position [margin] points inside the visible part. */
    fun reveal(u: UnitPoint, margin: Double) {
        val p = point(u)
        val v = visible
        fun away(at: Double, low: Double, high: Double) = if (at < low) low - at else if (at > high) high - at else 0.0
        val mx = min(margin, v.width / 3)
        val my = min(margin, v.height / 3)
        val d = Vec(away(p.x, v.x + mx, v.maxX - mx), away(p.y, v.y + my, v.maxY - my))
        if (d != Vec.ZERO) pan(d)
    }

    /** No gap at an edge while there is content beyond it; centred when it all fits. */
    private fun clamp() {
        val s = size
        val v = visible
        if (s.isEmpty) return
        val f = frame
        val x = if (s.width <= v.width) v.midX - s.width / 2 else min(max(f.x, v.maxX - s.width), v.x)
        val y = if (s.height <= v.height) v.midY - s.height / 2 else min(max(f.y, v.maxY - s.height), v.y)
        offset = Vec(x + s.width / 2 - area.midX, y + s.height / 2 - area.midY)
    }

    private companion object { const val MAX_ZOOM = 8.0 }
}

/**
 * One finger pushing what is under it. The picture moves where it can; a slide in a
 * direction where it can't belongs to the content, which then keeps it to the end.
 */
class PicturePush {
    enum class Owner { Undecided, Picture, Content }

    var owner = Owner.Undecided
        private set
    private var moved = Vec.ZERO
    private var spilled = Vec.ZERO

    /** Moves the picture by what it can take and returns what the content gets. */
    fun slide(d: Vec, viewport: Viewport): Vec {
        if (owner == Owner.Content) return d
        val rest = viewport.pan(d)
        if (owner != Owner.Undecided) return Vec.ZERO
        spilled += rest
        moved += d - rest
        if (spilled.length > 10 && spilled.length > moved.length) {
            owner = Owner.Content
            return spilled
        }
        if (moved.length > 10) owner = Owner.Picture
        return Vec.ZERO
    }
}

/** Fading motion after a flick, stepped once per frame. */
class Momentum private constructor(private var velocity: Vec) {
    /** Distance for this frame, or null once it has come to rest. */
    fun step(dt: Double): Vec? {
        velocity *= Math.pow(DECAY, dt)
        return if (velocity.length > 12) velocity * dt else null
    }

    companion object {
        /** Speed left after one second. */
        private const val DECAY = 0.135

        /** Null when the flick was too gentle to go on. */
        fun of(velocity: Vec): Momentum? = if (velocity.length > 60) Momentum(velocity) else null
    }
}
