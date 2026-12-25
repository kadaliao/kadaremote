package com.kadaliao.kadaremote.core

import com.kadaliao.kadaremote.core.TouchAction.*
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.abs
import kotlin.math.min

/** Plays a scripted finger sequence, calling `tick` when it falls due. */
private class Hand(mode: PointerMode) {
    val i = TouchInterpreter().also { it.mode = mode }
    var now = 10.0
    val out = ArrayList<TouchAction>()

    fun wait(t: Double) {
        i.deadline?.let { if (it <= now + t) out += i.tick(it) }
        now += t
    }
    fun down(id: Int, x: Double, y: Double) { out += i.began(id, Vec(x, y), now) }
    fun up(id: Int) { out += i.ended(id, now) }
    /** Moves fingers along straight lines in 8 ms steps. */
    fun slide(vararg paths: Triple<Int, Vec, Vec>, steps: Int = 10) {
        for (s in 1..steps) {
            wait(0.008)
            out += i.moved(paths.map { (id, from, to) -> id to from + (to - from) * (s.toDouble() / steps) }, now)
        }
    }
    fun sum(pick: (TouchAction) -> Vec?) = out.mapNotNull(pick).fold(Vec.ZERO, Vec::plus)
}

private fun v(x: Int, y: Int) = Vec(x.toDouble(), y.toDouble())
private fun Hand.down(id: Int, x: Int, y: Int) = down(id, x.toDouble(), y.toDouble())
private fun path(id: Int, from: Vec, to: Vec) = Triple(id, from, to)

class TouchModeTest {
    private val h = Hand(PointerMode.Touch)

    @Test fun tapClicksUnderTheFinger() {
        h.down(1, 100, 50); h.wait(0.08); h.up(1)
        assertEquals(listOf(Click(v(100, 50), 1)), h.out)
    }

    @Test fun secondTapIsADoubleClickAtTheSamePlace() {
        h.down(1, 100, 50); h.wait(0.06); h.up(1); h.wait(0.12)
        h.down(2, 112, 58); h.wait(0.06); h.up(2)
        assertEquals(Click(v(100, 50), 2), h.out.last())
        h.wait(0.6); h.down(3, 100, 50); h.wait(0.05); h.up(3)
        assertEquals(Click(v(100, 50), 1), h.out.last())
    }

    @Test fun farApartTapsStaySingle() {
        h.down(1, 100, 50); h.wait(0.05); h.up(1); h.wait(0.1)
        h.down(2, 300, 50); h.wait(0.05); h.up(2)
        assertEquals(Click(v(300, 50), 1), h.out.last())
    }

    @Test fun holdThenLiftIsARightClick() {
        h.down(1, 40, 40); h.wait(0.5); h.up(1)
        assertEquals(listOf(Armed, RightClick(v(40, 40))), h.out)
    }

    @Test fun holdThenMoveDragsFromTheStart() {
        h.down(1, 40, 40); h.wait(0.5)
        h.slide(path(1, v(40, 40), v(140, 40))); h.up(1)
        assertEquals(listOf(Armed, Press(v(40, 40))), h.out.take(2))
        assertEquals(listOf(Drag(v(140, 40)), Release), h.out.takeLast(2))
    }

    @Test fun slidePushesAndThrows() {
        h.down(1, 100, 300)
        h.slide(path(1, v(100, 300), v(100, 200))); h.up(1)
        assertEquals(SlideBegan(v(100, 300)), h.out[0])
        assertTrue(h.sum { (it as? Slide)?.by }.y < -80)
        assertTrue((h.out.last() as SlideEnded).velocity.y < -800)
    }

    @Test fun restingBeforeLiftingDoesNotThrow() {
        h.down(1, 100, 300)
        h.slide(path(1, v(100, 300), v(100, 200))); h.wait(0.2); h.up(1)
        assertEquals(SlideEnded(Vec.ZERO), h.out.last())
    }

    @Test fun aSecondFingerEndsTheSlide() {
        h.down(1, 100, 100)
        h.slide(path(1, v(100, 100), v(160, 100))); h.down(2, 200, 100)
        assertEquals(SlideEnded(Vec.ZERO), h.out.last())
    }

    @Test fun neverMovesAPointer() {
        h.down(1, 100, 100); h.slide(path(1, v(100, 100), v(160, 180))); h.up(1)
        assertTrue(h.out.none { it is MovePointer })
    }

    @Test fun parallelFingersScroll() {
        h.down(1, 100, 200); h.down(2, 160, 205)
        h.slide(path(1, v(100, 200), v(103, 120)), path(2, v(160, 205), v(166, 122)))
        h.up(1); h.up(2)
        assertTrue(h.sum { (it as? Scroll)?.by }.y < -50)
        assertTrue(h.out.none { it is Zoom })
        assertEquals(1, h.out.count { it is ScrollEnded })
    }

    @Test fun spreadingFingersZoom() {
        h.down(1, 180, 100); h.down(2, 220, 100)
        h.slide(path(1, v(180, 100), v(100, 100)), path(2, v(220, 100), v(300, 100)))
        h.up(1); h.up(2)
        assertTrue(h.out.filterIsInstance<Zoom>().fold(1.0) { f, z -> f * z.by } > 2.5)
        assertTrue(h.out.none { it is ScrollBegan })
    }

    @Test fun threeFingers() {
        for (id in 1..3) h.down(id, id * 60, 300)
        h.slide(*(1..3).map { path(it, v(it * 60, 300), v(it * 60, 200)) }.toTypedArray())
        for (id in 1..3) h.up(id)
        assertEquals(listOf(ThreeFingerSwipe(SwipeDirection.Up)), h.out)
        h.out.clear()
        for (id in 1..3) h.down(id, id * 60, 300)
        h.wait(0.1)
        for (id in 1..3) h.up(id)
        assertEquals(listOf(ThreeFingerTap), h.out)
    }

    @Test fun aSecondFingerDuringADragChangesNothing() {
        h.down(1, 40, 40); h.wait(0.5)
        h.slide(path(1, v(40, 40), v(90, 40)))
        h.down(2, 300, 300); h.up(2)
        assertTrue(Release !in h.out)
        h.up(1)
        assertEquals(Release, h.out.last())
    }
}

class PointerModeTest {
    private val h = Hand(PointerMode.Pointer)

    @Test fun twoFingerTapIsARightClick() {
        for ((mode, at) in listOf(PointerMode.Touch to v(130, 100), PointerMode.Pointer to null)) {
            val h = Hand(mode)
            h.down(1, 100, 100); h.wait(0.02); h.down(2, 160, 100); h.wait(0.08); h.up(1); h.wait(0.01); h.up(2)
            assertEquals(listOf(RightClick(at)), h.out)
        }
    }

    @Test fun slideMovesPointerFasterWhenQuick() {
        fun travel(steps: Int): Double {
            val h = Hand(PointerMode.Pointer)
            h.down(1, 0, 0)
            h.slide(path(1, v(0, 0), v(100, 0)), steps = steps); h.up(1)
            return h.sum { (it as? MovePointer)?.by }.x
        }
        assertTrue(travel(8) > travel(300) * 1.5)
        assertTrue(travel(300) in 70.0..130.0)
    }

    @Test fun tapClicksWhereThePointerIs() {
        h.down(1, 5, 5); h.wait(0.05); h.up(1); h.wait(0.1); h.down(2, 200, 90); h.wait(0.05); h.up(2)
        assertEquals(listOf(Click(null, 1), Click(null, 2)), h.out)
    }

    @Test fun tapThenSlideDrags() {
        h.down(1, 50, 50); h.wait(0.05); h.up(1); h.wait(0.1)
        h.down(2, 50, 50); h.slide(path(2, v(50, 50), v(120, 50))); h.up(2)
        assertEquals(Press(null), h.out[1])
        assertEquals(Release, h.out.last())
    }

    @Test fun cancellingReleasesTheButton() {
        h.down(1, 50, 50); h.wait(0.5); h.slide(path(1, v(50, 50), v(90, 50)))
        assertEquals(listOf(Release), h.i.cancelled())
    }

    @Test fun momentumFadesOut() {
        val m = Momentum.of(v(0, -2000))!!
        var distance = 0.0
        var frames = 0
        while (true) { distance += (m.step(1 / 60.0) ?: break).y; frames++ }
        assertTrue(frames in 60..220 && distance < -600 && distance > -1300)
        assertNull(Momentum.of(v(10, 10)))
    }
}

class ViewportTest {
    private fun make() = Viewport().apply { area = Box(60.0, 0.0, 800.0, 400.0); content = Size(1920.0, 1080.0) }
    private fun near(a: Double, b: Double) = assertEquals(a, b, 0.01)

    @Test fun fitsAndMapsBothWays() {
        val v = make()
        near(400.0, v.frame.height); near(460.0, v.frame.midX)
        val back = v.unit(v.point(UnitPoint(0.25, 0.75)))
        assertTrue(abs(back.x - 0.25) < 1e-9 && abs(back.y - 0.75) < 1e-9)
    }

    @Test fun zoomKeepsTheAnchor() {
        val v = make()
        val anchor = v(400, 150)
        val before = v.unit(anchor)
        v.zoom(3.0, anchor)
        val after = v.unit(anchor)
        assertTrue(abs(before.x - after.x) < 1e-6 && abs(before.y - after.y) < 1e-6)
        v.zoom(0.01, anchor)
        near(1.0, v.zoom); near(460.0, v.frame.midX)
    }

    @Test fun panStopsAtTheEdges() {
        val v = make()
        assertTrue(!v.overflows)
        v.zoom(4.0, v(460, 200))
        assertTrue(v.overflows)
        val left = v.pan(v(9999, 9999))
        assertTrue(left.x > 0 && left.y > 9000)
        assertEquals(Vec.ZERO, v.pan(v(-20, -10)))
        v.pan(v(9999, 9999))
        near(60.0, v.frame.x); near(0.0, v.frame.y)
        v.pan(v(-99999, -99999))
        near(860.0, v.frame.maxX); near(400.0, v.frame.maxY)
    }

    @Test fun keyboardKeepsScaleAndRevealsTheCaret() {
        val v = make()
        val scale = v.scale
        v.covered = 220.0
        assertEquals(scale, v.scale, 0.0)
        v.reveal(UnitPoint(0.5, 0.95), 40.0)
        // Above the keyboard, whose top edge is at 180.
        assertTrue(v.point(UnitPoint(0.5, 0.95)).y in 0.0..180.0)
        v.covered = 0.0
        near(0.0, v.frame.y)
    }

    /** A phone held upright: the wide picture is as tall as the phone. */
    private fun upright() = Viewport().apply { area = Box(0.0, 50.0, 440.0, 900.0); fills = true; content = Size(1920.0, 1080.0) }

    @Test fun fillsAnUprightPhone() {
        val v = upright()
        near(900.0, v.frame.height)
        assertTrue(v.frame.width > 1500 && v.overflows)
        v.center(UnitPoint(0.0, 0.0))
        near(0.0, v.frame.x); near(50.0, v.frame.y)
        // Pinched together all of it shows, and no smaller.
        v.zoom(0.01, v(220, 500))
        near(440.0, v.frame.width); near(500.0, v.frame.midY)
        assertTrue(!v.overflows)
        v.fills = false
        near(1.0, v.zoom); near(440.0, v.frame.width)
    }

    @Test fun slideMovesThePictureSidewaysAndTheContentUpwards() {
        val v = upright()
        var push = PicturePush()
        var given = Vec.ZERO
        val left = v.frame.x
        // Sideways, and a little crooked.
        repeat(40) { given += push.slide(v(-5, 1), v) }
        assertEquals(PicturePush.Owner.Picture, push.owner)
        assertEquals(Vec.ZERO, given)
        near(left - 200, v.frame.x)
        // Upwards, a little crooked as well: nothing of the way is lost.
        push = PicturePush()
        repeat(40) { given += push.slide(v(1, -5), v) }
        assertEquals(PicturePush.Owner.Content, push.owner)
        near(-200.0, given.y)
        // Starting at the edge the content gets it; reaching it on the way does not.
        v.pan(v(-9999, 0))
        push = PicturePush()
        near(-30.0, push.slide(v(-30, 0), v).x)
        assertEquals(PicturePush.Owner.Content, push.owner)
        v.pan(v(100, 0))
        push = PicturePush()
        repeat(60) { assertEquals(Vec.ZERO, push.slide(v(-5, 0), v)) }
    }
}

class DevicesTest {
    @Test fun virtualDisplayDependsOnTheHost() {
        val area = Size(832.0, 440.0)
        var p = DevicePreferences(virtualSize = VirtualSize.desktop, extends = true)
        assertEquals(DisplaySelection.Virtual(1920, 1080, true), p.virtualDisplay(area, true, modern = true))
        assertEquals(DisplaySelection.Fitted(1920, 1080), p.virtualDisplay(area, true, modern = false))
        // Nothing chosen: the computer keeps its own size.
        p = DevicePreferences()
        assertEquals(DisplaySelection.Virtual(0, 0, false), p.virtualDisplay(area, true, modern = true))
        assertEquals(DisplaySelection.Fitted(1920, 1080), p.virtualDisplay(area, true, modern = false))
        p = DevicePreferences(virtualSize = VirtualSize.device)
        assertEquals(DisplaySelection.Virtual(1248, 660, false), p.virtualDisplay(area, true, modern = true))
        val upright = DevicePreferences(virtualSize = VirtualSize.upright).virtualDisplay(area, true, modern = true) as DisplaySelection.Virtual
        assertTrue(upright.width < upright.height)
    }

    @Test fun shieldLocksUnlessToldNotTo() {
        val p = DevicePreferences()
        assertNull(p.stream(false).shield)
        assertNull(p.stream(false).lockAfter)
        assertEquals(true, p.copy(shield = true).stream(false).lockAfter)
        assertEquals(false, p.copy(shield = true, lockAfter = false).stream(false).lockAfter)
    }

    @Test fun fittedDisplaysKeepTheirShapeAndStaySharp() {
        for (area in listOf(Size(402.0, 778.0), Size(750.0, 402.0), Size(375.0, 647.0), Size(480.0, 300.0))) for (text in FittedText.entries) {
            val (w, h) = text.size(area, true)
            assertTrue(min(w, h) >= 538)
            assertEquals(area.width / area.height, w.toDouble() / h, 0.01)
        }
        val widths = FittedText.entries.map { it.size(Size(402.0, 778.0), true).first }
        assertEquals(widths.sorted().distinct(), widths)
    }

    @Test fun rememberedAcrossLaunchesAndNotTwice() {
        val folder = File.createTempFile("kada", "").apply { delete(); mkdirs() }
        try {
            val store = DeviceStore(folder)
            val a = store.add(SavedDevice("书房", listOf("10.0.0.2"), fingerprint = "ABCD"))
            assertEquals(a.id, store.add(SavedDevice("书房", listOf("100.64.0.2", "10.0.0.2"))).id)
            store.update(a.id) { it.copy(preferences = it.preferences.copy(quality = QualityLevel.saver)) }
            val again = DeviceStore(folder).devices.value.single()
            assertEquals(listOf("100.64.0.2", "10.0.0.2"), again.addresses)
            assertEquals(QualityLevel.saver, again.preferences.quality)
            store.remove(a.id)
            assertTrue(DeviceStore(folder).devices.value.isEmpty())
        } finally { folder.deleteRecursively() }
    }

    @Test fun typedAddresses() {
        assertEquals(listOf("mac.local"), parseAddress(" mac.local ")!!.addresses)
        assertEquals(47821, parseAddress("10.0.0.2:47821")!!.port)
        assertEquals(Wire.DEFAULT_PORT, parseAddress("fd7a:115c:a1e0::9")!!.port)
        assertNull(parseAddress("10.0.0.2:99999"))
        assertNull(parseAddress("a b"))
    }
}
