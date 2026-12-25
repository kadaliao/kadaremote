package com.kadaliao.kadaremote.terminal

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.Typeface
import android.view.ActionMode
import android.view.GestureDetector
import android.view.HapticFeedbackConstants
import android.view.InputDevice
import android.view.KeyEvent
import android.view.Menu
import android.view.MenuItem
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.OverScroller
import androidx.core.net.toUri
import com.kadaliao.kadaremote.TextInput
import com.termux.terminal.TerminalEmulator
import com.termux.view.TerminalRenderer
import kotlin.math.abs

/** Draws the terminal and takes keys, scrolling and selecting. */
@SuppressLint("ViewConstructor")
class TerminalPad(context: Context, private val bridge: TerminalBridge) : View(context) {
    private class Cell(val column: Int, val row: Int) : Comparable<Cell> {
        override fun compareTo(other: Cell) = compareValuesBy(this, other, Cell::row, Cell::column)
    }

    private var renderer = TerminalRenderer(30, Typeface.MONOSPACE)
    private var textSize = 0
    /** The first line shown: 0 for the screen itself, less for what has scrolled away. */
    private var top = 0
    private var rest = 0f
    private val scroller = OverScroller(context)
    private var flung = 0

    private var selection: ClosedRange<Cell>? = null
    private var selecting = false
    private var anchor: ClosedRange<Cell>? = null
    private var actions: ActionMode? = null

    private val line = Paint(Paint.ANTI_ALIAS_FLAG)

    init {
        setBackgroundColor(Color.BLACK)
        isFocusable = true
        isFocusableInTouchMode = true
        defaultFocusHighlightEnabled = false
        contentDescription = "终端"
        bridge.onChange = ::changed
    }

    /** In scale-independent pixels. */
    fun setFont(size: Float) {
        val pixels = (size * resources.displayMetrics.density * resources.configuration.fontScale).toInt()
        if (pixels == textSize) return
        textSize = pixels
        renderer = TerminalRenderer(pixels, Typeface.MONOSPACE)
        measure()
    }

    private fun measure() {
        if (textSize == 0 || width < 20 || height < 20) return
        clear()
        bridge.resize((width / renderer.fontWidth).toInt(), height / renderer.fontLineSpacing, renderer.fontWidth.toInt(), renderer.fontLineSpacing)
        top = 0
        invalidate()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        measure()
    }

    private fun changed() {
        val e = bridge.emulator ?: return
        val moved = e.scrollCounter
        e.clearScrollCounter()
        // Whoever reads something further up goes on reading it.
        if (top != 0) top = maxOf(top - moved, -e.screen.activeTranscriptRows)
        selection?.let { s -> if (moved > 0) selection = Cell(s.start.column, s.start.row - moved)..Cell(s.endInclusive.column, s.endInclusive.row - moved) }
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val e = bridge.emulator ?: return
        val s = selection
        renderer.render(e, canvas, top, s?.start?.row ?: -1, s?.endInclusive?.row ?: -1, s?.start?.column ?: -1, s?.endInclusive?.column ?: -1)
        if (bridge.composing.isNotEmpty()) drawComposing(canvas, e)
    }

    /** What the input method has not handed over yet, at the cursor. */
    private fun drawComposing(canvas: Canvas, e: TerminalEmulator) {
        line.textSize = textSize.toFloat()
        line.typeface = Typeface.MONOSPACE
        val wide = line.measureText(bridge.composing)
        val x = (e.cursorCol * renderer.fontWidth).coerceAtMost(maxOf(0f, width - wide))
        val y = (e.cursorRow - top) * renderer.fontLineSpacing.toFloat()
        line.color = 0xFF2C2E35.toInt()
        canvas.drawRect(x, y, x + wide, y + renderer.fontLineSpacing, line)
        line.color = Color.WHITE
        canvas.drawText(bridge.composing, x, y - line.ascent() + (renderer.fontLineSpacing - (line.descent() - line.ascent())) / 2, line)
        canvas.drawRect(x, y + renderer.fontLineSpacing - 3, x + wide, y + renderer.fontLineSpacing, line)
    }

    // MARK: Scrolling

    private fun scroll(lines: Int, at: MotionEvent?) {
        val e = bridge.emulator ?: return
        if (lines == 0) return
        when {
            e.isMouseTrackingActive -> {
                val cell = at?.let(::cell)
                repeat(abs(lines)) {
                    e.sendMouseEvent(if (lines < 0) TerminalEmulator.MOUSE_WHEELUP_BUTTON else TerminalEmulator.MOUSE_WHEELDOWN_BUTTON, (cell?.column ?: 0) + 1, (cell?.row ?: 0) - top + 1, true)
                }
            }
            // Programs that fill the screen have nothing above it, but many move with the arrow keys.
            e.isAlternateBufferActive -> repeat(abs(lines)) { bridge.press(if (lines < 0) KeyEvent.KEYCODE_DPAD_UP else KeyEvent.KEYCODE_DPAD_DOWN) }
            else -> {
                top = (top + lines).coerceIn(-e.screen.activeTranscriptRows, 0)
                invalidate()
            }
        }
    }

    override fun computeScroll() {
        if (!scroller.computeScrollOffset()) return
        val lines = scroller.currY / renderer.fontLineSpacing - flung
        flung += lines
        scroll(lines, null)
        postInvalidateOnAnimation()
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (event.actionMasked != MotionEvent.ACTION_SCROLL || !event.isFromSource(InputDevice.SOURCE_CLASS_POINTER)) return super.onGenericMotionEvent(event)
        scroll((-3 * event.getAxisValue(MotionEvent.AXIS_VSCROLL)).toInt(), event)
        return true
    }

    // MARK: Touch

    private val gestures = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(event: MotionEvent): Boolean {
            scroller.forceFinished(true)
            rest = 0f
            return true
        }

        override fun onSingleTapUp(event: MotionEvent): Boolean {
            if (selection != null) { clear(); return true }
            val e = bridge.emulator
            if (e?.isMouseTrackingActive == true && top == 0) {
                val at = cell(event)
                e.sendMouseEvent(TerminalEmulator.MOUSE_LEFT_BUTTON, at.column + 1, at.row + 1, true)
                e.sendMouseEvent(TerminalEmulator.MOUSE_LEFT_BUTTON, at.column + 1, at.row + 1, false)
            }
            showKeyboard()
            return true
        }

        override fun onScroll(first: MotionEvent?, event: MotionEvent, dx: Float, dy: Float): Boolean {
            if (selecting) return true
            rest += dy
            val lines = (rest / renderer.fontLineSpacing).toInt()
            rest -= lines * renderer.fontLineSpacing
            scroll(lines, event)
            return true
        }

        override fun onFling(first: MotionEvent?, event: MotionEvent, vx: Float, vy: Float): Boolean {
            // Rolling on suits text that is only read, not a program that gets a key for every line.
            if (selecting || bridge.emulator?.let { it.isAlternateBufferActive || it.isMouseTrackingActive } != false) return true
            flung = 0
            scroller.fling(0, 0, 0, -vy.toInt(), 0, 0, -1_000_000, 1_000_000)
            postInvalidateOnAnimation()
            return true
        }

        override fun onLongPress(event: MotionEvent) {
            val word = word(cell(event)) ?: return
            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            selecting = true
            anchor = word
            selection = word
            invalidate()
        }
    })

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        gestures.onTouchEvent(event)
        if (!selecting) return true
        when (event.actionMasked) {
            MotionEvent.ACTION_MOVE -> anchor?.let { a ->
                val to = cell(event)
                selection = minOf(a.start, to)..maxOf(a.endInclusive, to)
                invalidate()
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                selecting = false
                offer()
            }
        }
        return true
    }

    private fun cell(event: MotionEvent): Cell {
        val e = bridge.emulator ?: return Cell(0, 0)
        return Cell((event.x / renderer.fontWidth).toInt().coerceIn(0, e.mColumns - 1), (event.y / renderer.fontLineSpacing).toInt().coerceIn(0, e.mRows - 1) + top)
    }

    // MARK: Selecting

    private fun text(range: ClosedRange<Cell>) = bridge.emulator?.getSelectedText(range.start.column, range.start.row, range.endInclusive.column, range.endInclusive.row).orEmpty()

    /** What is written at a cell, up to the next blank on both sides. */
    private fun word(at: Cell): ClosedRange<Cell>? {
        val e = bridge.emulator ?: return null
        fun blank(column: Int) = text(Cell(column, at.row)..Cell(column, at.row)).isBlank()
        if (blank(at.column)) return at..at
        var from = at.column
        var to = at.column
        while (from > 0 && !blank(from - 1)) from--
        while (to < e.mColumns - 1 && !blank(to + 1)) to++
        return Cell(from, at.row)..Cell(to, at.row)
    }

    private fun clear() {
        selection = null
        actions?.finish()
        actions = null
        invalidate()
    }

    private fun offer() {
        actions = startActionMode(object : ActionMode.Callback2() {
            override fun onCreateActionMode(mode: ActionMode, menu: Menu): Boolean {
                menu.add(0, 1, 0, "复制")
                menu.add(0, 2, 1, "粘贴")
                // What a link leads to is up to the other computer, so only web pages.
                if (link() != null) menu.add(0, 3, 2, "打开链接")
                return true
            }

            override fun onPrepareActionMode(mode: ActionMode, menu: Menu) = false

            override fun onActionItemClicked(mode: ActionMode, item: MenuItem): Boolean {
                when (item.itemId) {
                    1 -> selection?.let { bridge.copy(text(it)) }
                    2 -> bridge.paste()
                    3 -> link()?.let { try { context.startActivity(Intent(Intent.ACTION_VIEW, it.toUri())) } catch (_: RuntimeException) {} }
                }
                clear()
                return true
            }

            override fun onDestroyActionMode(mode: ActionMode) {
                actions = null
                selection = null
                invalidate()
            }

            override fun onGetContentRect(mode: ActionMode, view: View, out: Rect) {
                val s = selection ?: return super.onGetContentRect(mode, view, out)
                val height = renderer.fontLineSpacing
                out.set((s.start.column * renderer.fontWidth).toInt(), (s.start.row - top) * height, ((s.endInclusive.column + 1) * renderer.fontWidth).toInt(), (s.endInclusive.row - top + 1) * height)
                if (out.right <= out.left) { out.left = 0; out.right = width }
            }
        }, ActionMode.TYPE_FLOATING)
    }

    private fun link() = selection?.let(::text)?.let { Regex("https?://[^\\s\"'<>]+").find(it.replace("\n", ""))?.value }

    // MARK: Keys

    private val methods get() = context.getSystemService(InputMethodManager::class.java)

    fun showKeyboard() {
        requestFocus()
        post { methods.showSoftInput(this, 0) }
    }

    fun hideKeyboard() { methods.hideSoftInputFromWindow(windowToken, 0) }

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(info: EditorInfo): InputConnection {
        TextInput.describe(info)
        return TextInput(this, bridge)
    }

    override fun onKeyDown(code: Int, event: KeyEvent) = typed(bridge.key(event)) || super.onKeyDown(code, event)

    private fun typed(done: Boolean): Boolean {
        if (done && top != 0) { top = 0; invalidate() }
        return done
    }
}
