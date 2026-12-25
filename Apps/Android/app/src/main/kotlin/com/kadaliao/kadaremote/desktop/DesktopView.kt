package com.kadaliao.kadaremote.desktop

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Choreographer
import android.view.HapticFeedbackConstants
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.PixelCopy
import android.view.PointerIcon
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.kadaliao.kadaremote.KeyboardTab
import com.kadaliao.kadaremote.TextInput
import com.kadaliao.kadaremote.core.Box
import com.kadaliao.kadaremote.core.InputEvent
import com.kadaliao.kadaremote.core.MouseButton
import com.kadaliao.kadaremote.core.RemoteSession
import com.kadaliao.kadaremote.core.ScrollPhase
import com.kadaliao.kadaremote.core.Size
import com.kadaliao.kadaremote.core.TouchAction
import com.kadaliao.kadaremote.core.Vec
import kotlin.math.max
import kotlin.math.min

/**
 * Shows the picture and the pointer and turns fingers, mouse, trackpad, keys and the
 * input method into input. Lies below the controls in a view of its own, so that Android
 * gives each finger to what it touches.
 */
@SuppressLint("ViewConstructor")
class DesktopView(context: Context, private val model: DesktopModel) : FrameLayout(context), SurfaceHolder.Callback, Choreographer.FrameCallback {
    private val density = resources.displayMetrics.density.toDouble()
    private val picture = SurfaceView(context)
    private val marks = Marks(context)
    private var lastTick = 0L
    private var ticking = false

    /** This touch only stopped a coasting scroll; its tap is not a click. */
    private val swallowed = HashSet<Int>()
    private class PointerClick(val time: Long, val at: Vec, val count: Int)
    private var lastPointerClick = PointerClick(0, Vec.ZERO, 0)
    private val pointerButtons = HashSet<MouseButton>()

    /** The input method types here. */
    private var editing = false
    private var keyboardShown = false

    init {
        setBackgroundColor(Color.BLACK)
        addView(picture)
        addView(marks)
        picture.pivotX = 0f
        picture.pivotY = 0f
        picture.holder.addCallback(this)
        isFocusable = true
        isFocusableInTouchMode = true
        defaultFocusHighlightEnabled = false
        contentDescription = "电脑桌面"
        // The computer's own pointer is drawn instead.
        pointerIcon = PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL)
        model.onMark = marks::mark
        model.onHaptic = { kind ->
            performHapticFeedback(when (kind) {
                Haptic.Hold -> HapticFeedbackConstants.LONG_PRESS
                Haptic.Light -> HapticFeedbackConstants.CONTEXT_CLICK
                Haptic.Key -> HapticFeedbackConstants.KEYBOARD_TAP
            })
        }
        ViewCompat.setOnApplyWindowInsetsListener(this) { _, insets ->
            val shown = insets.isVisible(WindowInsetsCompat.Type.ime())
            // The system took the keyboard away, for example with its own hide key.
            if (keyboardShown && !shown && model.keyboard == KeyboardTab.Text) model.closeKeyboard()
            keyboardShown = shown
            requestLayout()
            insets
        }
    }

    // MARK: Picture

    override fun surfaceCreated(holder: SurfaceHolder) {
        if (Build.VERSION.SDK_INT >= 30) holder.surface.setFrameRate(model.session.preferences.value.fps.toFloat(), Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
        model.video.attach(holder.surface)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
    override fun surfaceDestroyed(holder: SurfaceHolder) = model.video.detach(holder.surface)

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        ticking = true
        lastTick = 0
        Choreographer.getInstance().postFrameCallback(this)
        requestFocus()
        ViewCompat.requestApplyInsets(this)
    }

    override fun onDetachedFromWindow() {
        super.onDetachedFromWindow()
        ticking = false
        Choreographer.getInstance().removeFrameCallback(this)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        super.onLayout(changed, l, t, r, b)
        val cutout = rootWindowInsets?.displayCutout
        val w = width / density
        val h = height / density
        val landscape = w > h
        fun dp(px: Int?) = (px ?: 0) / density
        // Keep clear of the camera cutout.
        val left = dp(cutout?.safeInsetLeft)
        val top = if (landscape) 0.0 else dp(cutout?.safeInsetTop)
        val right = dp(cutout?.safeInsetRight)
        val deep = max(dp(cutout?.safeInsetTop), max(left, right))
        model.areaChanged(Box(left, top, w - left - right, h - top), Size(max(w, h) - deep, min(w, h)))
        // All of the screen, or Android takes swipes from the edges for itself.
        systemGestureExclusionRects = listOf(Rect(0, 0, width, height))
        place()
    }

    override fun doFrame(time: Long) {
        if (!ticking) return
        Choreographer.getInstance().postFrameCallback(this)
        val passed = if (lastTick == 0L) 0.0 else (time - lastTick) / 1e9
        lastTick = time
        val now = SystemClock.uptimeMillis() / 1000.0
        // After a hiccup the finger may have moved long ago, and only the news of it is late: not a long press.
        if (passed < 0.1 && model.interpreter.deadline?.let { now >= it } == true) model.perform(model.interpreter.tick(now))
        model.step(min(0.05, passed))
        place()
    }

    /** The view of the picture always fills the screen and is only drawn elsewhere, since every new layout would cost a frame. */
    private fun place() {
        model.syncContentSize()
        if (width == 0 || height == 0) return
        val f = model.viewport.frame
        val sx = (f.width * density / width).toFloat()
        val sy = (f.height * density / height).toFloat()
        val x = (f.x * density).toFloat()
        val y = (f.y * density).toFloat()
        if (sx > 0 && sy > 0 && (picture.scaleX != sx || picture.scaleY != sy || picture.translationX != x || picture.translationY != y)) {
            picture.scaleX = sx
            picture.scaleY = sy
            picture.translationX = x
            picture.translationY = y
        }
        marks.follow()
    }

    /** What is shown now, for the list of computers. Null when that cannot be told quickly. */
    fun capture(done: (Bitmap?) -> Unit) {
        val size = model.session.videoSize.value
        if (model.session.stream.value != RemoteSession.Stream.Live || size.isEmpty || !picture.holder.surface.isValid) return done(null)
        val scale = min(1.0, 900 / size.width)
        val bitmap = Bitmap.createBitmap(max(1, (size.width * scale).toInt()), max(1, (size.height * scale).toInt()), Bitmap.Config.ARGB_8888)
        val main = Handler(Looper.getMainLooper())
        var answered = false
        fun answer(result: Bitmap?) { if (!answered) { answered = true; done(result) } }
        main.postDelayed({ answer(null) }, 250)
        try { PixelCopy.request(picture, bitmap, { answer(if (it == PixelCopy.SUCCESS) bitmap else null) }, main) } catch (_: IllegalArgumentException) { answer(null) }
    }

    // MARK: Fingers

    private fun Vec(event: MotionEvent, i: Int) = Vec(event.getX(i) / density, event.getY(i) / density)
    private fun isPointer(event: MotionEvent) = event.isFromSource(InputDevice.SOURCE_MOUSE)

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        // Keys follow, wherever they went before.
        if (event.actionMasked == MotionEvent.ACTION_DOWN && !isFocused) requestFocus()
        if (isPointer(event)) return pointerTouch(event)
        val now = event.eventTime / 1000.0
        val i = event.actionIndex
        val id = event.getPointerId(i)
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                model.usesPointerDevice = false
                if (event.actionMasked == MotionEvent.ACTION_DOWN) { swallowed.clear(); marks.finger = Vec(event, i) }
                if (model.isCoasting) { model.stopMomentum(); swallowed += id } else model.perform(model.interpreter.began(id, Vec(event, i), now))
            }
            MotionEvent.ACTION_MOVE -> {
                val moves = ArrayList<Pair<Int, Vec>>(event.pointerCount)
                for (n in 0 until event.pointerCount) {
                    val finger = event.getPointerId(n)
                    val to = Vec(event, n)
                    if (finger in swallowed) {
                        val from = if (event.historySize > 0) Vec(event.getHistoricalX(n, 0) / density, event.getHistoricalY(n, 0) / density) else to
                        if (from == to) continue
                        // It turned into a new gesture after all.
                        swallowed -= finger
                        model.perform(model.interpreter.began(finger, from, now))
                    }
                    moves += finger to to
                }
                if (moves.isNotEmpty()) {
                    marks.finger = moves[0].second
                    model.perform(model.interpreter.moved(moves, now))
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> if (!swallowed.remove(id)) model.perform(model.interpreter.ended(id, now))
            MotionEvent.ACTION_CANCEL -> {
                swallowed.clear()
                marks.mark(TouchMark.Lift)
                model.perform(model.interpreter.cancelled())
            }
        }
        return true
    }

    // MARK: Mouse and trackpad

    private fun moveTo(event: MotionEvent) {
        model.usesPointerDevice = true
        model.session.send(InputEvent.Move(model.viewport.unit(Vec(event, 0))))
    }

    /** Buttons come through [onGenericMotionEvent]; this is what moves while one is down, and the gestures of a trackpad. */
    private fun pointerTouch(event: MotionEvent): Boolean {
        val gesture = if (Build.VERSION.SDK_INT >= 34) event.classification else MotionEvent.CLASSIFICATION_NONE
        if (Build.VERSION.SDK_INT >= 34 && gesture == MotionEvent.CLASSIFICATION_TWO_FINGER_SWIPE) {
            var d = Vec.ZERO
            fun add(x: Float, y: Float) { d += Vec(-x / density, -y / density) }
            for (h in 0 until event.historySize) add(event.getHistoricalAxisValue(MotionEvent.AXIS_GESTURE_SCROLL_X_DISTANCE, h), event.getHistoricalAxisValue(MotionEvent.AXIS_GESTURE_SCROLL_Y_DISTANCE, h))
            add(event.getAxisValue(MotionEvent.AXIS_GESTURE_SCROLL_X_DISTANCE), event.getAxisValue(MotionEvent.AXIS_GESTURE_SCROLL_Y_DISTANCE))
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> model.perform(listOf(TouchAction.ScrollBegan(null)))
                MotionEvent.ACTION_MOVE -> if (d != Vec.ZERO) model.perform(listOf(TouchAction.Scroll(d)))
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> model.perform(listOf(TouchAction.ScrollEnded(Vec.ZERO)))
            }
            return true
        }
        if (Build.VERSION.SDK_INT >= 34 && gesture == MotionEvent.CLASSIFICATION_PINCH) {
            val by = event.getAxisValue(MotionEvent.AXIS_GESTURE_PINCH_SCALE_FACTOR).toDouble()
            if (event.actionMasked == MotionEvent.ACTION_MOVE && by > 0) model.viewport.zoom(by, model.viewport.point(model.session.cursorPosition))
            return true
        }
        if (event.actionMasked == MotionEvent.ACTION_MOVE) moveTo(event)
        if (event.actionMasked == MotionEvent.ACTION_CANCEL) releaseButtons()
        return true
    }

    override fun onHoverEvent(event: MotionEvent): Boolean {
        if (!isPointer(event) || event.actionMasked == MotionEvent.ACTION_HOVER_EXIT) return super.onHoverEvent(event)
        moveTo(event)
        return true
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (!isPointer(event)) return super.onGenericMotionEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_SCROLL -> {
                val step = 48.0
                val d = Vec(-event.getAxisValue(MotionEvent.AXIS_HSCROLL) * step, event.getAxisValue(MotionEvent.AXIS_VSCROLL) * step)
                // A wheel has no beginning and no end.
                model.session.send(InputEvent.Scroll(d.x, d.y, ScrollPhase.None))
            }
            MotionEvent.ACTION_BUTTON_PRESS, MotionEvent.ACTION_BUTTON_RELEASE -> {
                val button = when (event.actionButton) {
                    MotionEvent.BUTTON_PRIMARY -> MouseButton.Left
                    MotionEvent.BUTTON_SECONDARY -> MouseButton.Right
                    MotionEvent.BUTTON_TERTIARY -> MouseButton.Middle
                    else -> return super.onGenericMotionEvent(event)
                }
                pressPointer(button, event.actionMasked == MotionEvent.ACTION_BUTTON_PRESS, Vec(event, 0), event.eventTime)
            }
            else -> return super.onGenericMotionEvent(event)
        }
        return true
    }

    private fun pressPointer(button: MouseButton, down: Boolean, at: Vec, time: Long) {
        model.usesPointerDevice = true
        if (down) {
            val last = lastPointerClick
            val again = time - last.time < 400 && (at - last.at).length < 6
            lastPointerClick = PointerClick(time, at, if (again) min(3, last.count + 1) else 1)
            pointerButtons += button
        } else if (!pointerButtons.remove(button)) return
        model.session.send(InputEvent.Button(button, down, lastPointerClick.count, model.viewport.unit(at)))
    }

    private fun releaseButtons() {
        pointerButtons.forEach { model.hold(it, false) }
        pointerButtons.clear()
    }

    // MARK: Keys

    override fun onKeyDown(code: Int, event: KeyEvent) = forward(event, true) || super.onKeyDown(code, event)
    override fun onKeyUp(code: Int, event: KeyEvent) = forward(event, false) || super.onKeyUp(code, event)

    private fun forward(event: KeyEvent, down: Boolean): Boolean {
        val usage = HardwareKeys.usage(event) ?: return false
        // Held modifiers repeat as well, which means nothing to the computer.
        if (event.repeatCount == 0 || usage < FIRST_MODIFIER) model.session.send(InputEvent.Key(usage, down))
        return true
    }

    override fun onWindowFocusChanged(focused: Boolean) {
        super.onWindowFocusChanged(focused)
        // Whatever is let go elsewhere is never heard of here.
        if (!focused) model.session.send(InputEvent.ReleaseAll) else if (editing) showKeyboard()
    }

    /** Brings up the system's keyboard or puts it away. */
    fun edit(on: Boolean) {
        if (on == editing) return
        editing = on
        val methods = context.getSystemService(InputMethodManager::class.java)
        requestFocus()
        if (on) {
            methods.restartInput(this)
            showKeyboard()
        } else {
            methods.hideSoftInputFromWindow(windowToken, 0)
            methods.restartInput(this)
        }
    }

    private fun showKeyboard() { post { if (editing) context.getSystemService(InputMethodManager::class.java).showSoftInput(this, 0) } }

    override fun onCheckIsTextEditor() = editing

    override fun onCreateInputConnection(info: EditorInfo): InputConnection? {
        if (!editing) return null
        TextInput.describe(info)
        return TextInput(this, model)
    }

    // MARK: Marks

    private class Dot(val at: Vec, val since: Long)

    /** The computer's pointer, and signs that a touch was taken before the picture can show it. */
    private inner class Marks(context: Context) : View(context) {
        var finger = Vec.ZERO
            set(value) { field = value; if (holding) invalidate() }
        private var holding = false
        private val dots = ArrayDeque<Dot>()

        private var cursor: RemoteSession.Cursor? = null
        private var cursorImage: Bitmap? = null
        private val cursorAt = RectF()
        private var cursorShown = false

        private val d = density.toFloat()
        private val smooth = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
        private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }

        fun mark(mark: TouchMark) {
            when (mark) {
                is TouchMark.Tap -> dots += Dot(mark.at, SystemClock.uptimeMillis())
                TouchMark.Hold -> holding = true
                TouchMark.Lift -> holding = false
            }
            invalidate()
        }

        fun follow() {
            val session = model.session
            val new = session.cursor
            if (new !== cursor) {
                cursor = new
                cursorImage = new?.let { BitmapFactory.decodeByteArray(it.png, 0, it.png.size) }
                invalidate()
            }
            val shape = new?.shape
            val shown = shape != null && cursorImage != null && !session.videoSize.value.isEmpty && session.cursorVisible && model.showsPointer
            if (shown != cursorShown) { cursorShown = shown; invalidate() }
            if (shown) {
                // On a phone a pointer drawn to scale would be a speck.
                val scale = max(model.viewport.scale, 0.8)
                val p = model.viewport.point(session.cursorPosition)
                val x = ((p.x - shape.hotX * scale) * density).toFloat()
                val y = ((p.y - shape.hotY * scale) * density).toFloat()
                val right = x + (shape.width * scale * density).toFloat()
                val bottom = y + (shape.height * scale * density).toFloat()
                if (cursorAt.left != x || cursorAt.top != y || cursorAt.right != right || cursorAt.bottom != bottom) { cursorAt.set(x, y, right, bottom); invalidate() }
            }
            if (dots.isNotEmpty()) invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            val now = SystemClock.uptimeMillis()
            while (dots.isNotEmpty() && now - dots.first().since > 280) dots.removeFirst()
            for (dot in dots) {
                val t = (now - dot.since) / 280f
                val eased = 1 - (1 - t) * (1 - t)
                val radius = 16 * d * (0.5f + 0.75f * eased)
                fill.alpha = (0.45f * 255 * (1 - eased)).toInt()
                canvas.drawCircle((dot.at.x * d).toFloat(), (dot.at.y * d).toFloat(), radius, fill)
                line.apply { color = Color.BLACK; alpha = (0.25f * 255 * (1 - eased)).toInt(); strokeWidth = d }
                canvas.drawCircle((dot.at.x * d).toFloat(), (dot.at.y * d).toFloat(), radius, line)
            }
            if (holding) {
                val x = (finger.x * d).toFloat()
                val y = (finger.y * d).toFloat()
                fill.alpha = 31
                canvas.drawCircle(x, y, 38 * d, fill)
                // Dark around it, to be seen on white as well.
                line.apply { color = Color.BLACK; alpha = 70; strokeWidth = 4 * d }
                canvas.drawCircle(x, y, 38 * d, line)
                line.apply { color = Color.WHITE; alpha = 217; strokeWidth = 2 * d }
                canvas.drawCircle(x, y, 38 * d, line)
            }
            val image = cursorImage
            if (cursorShown && image != null) canvas.drawBitmap(image, null, cursorAt, smooth)
        }
    }

    private companion object { const val FIRST_MODIFIER = 0xE0 }
}
