package com.kadaliao.kadaremote.desktop

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Backspace
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.KeyboardReturn
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.KeyboardArrowUp
import androidx.compose.material.icons.outlined.KeyboardHide
import androidx.compose.material.icons.outlined.UnfoldMore
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathBuilder
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.PopupProperties
import com.kadaliao.kadaremote.KeyboardTab
import com.kadaliao.kadaremote.core.Keys
import com.kadaliao.kadaremote.ui.solid
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Keys that let the picture behind them show through. */
private val LocalGlass = compositionLocalOf { false }
private val keyShape = RoundedCornerShape(7.dp)

@Composable
private fun keyColor(state: StickyState = StickyState.Off, down: Boolean = false) = when {
    state != StickyState.Off -> MaterialTheme.colorScheme.primary
    LocalGlass.current -> Color.Black.copy(alpha = if (down) 0.85f else 0.4f)
    down -> MaterialTheme.colorScheme.outline
    else -> MaterialTheme.colorScheme.surfaceContainerHighest
}

@Composable
private fun BoxScope.Face(label: String, icon: ImageVector?, caption: String?) {
    val glow = if (LocalGlass.current) TextStyle(shadow = Shadow(Color.Black.copy(alpha = 0.8f), blurRadius = 4f)) else TextStyle.Default
    Column(Modifier.align(Alignment.Center).padding(horizontal = 1.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        if (icon != null) Icon(icon, null, Modifier.size(20.dp), tint = Color.White)
        else Text(label, color = Color.White, fontSize = if (label.length > 2) 12.sp else 16.sp, lineHeight = 18.sp, fontWeight = FontWeight.Medium, maxLines = 1, softWrap = false, style = glow)
        if (caption != null) Text(caption, color = Color.White.copy(alpha = 0.7f), fontSize = 10.sp, lineHeight = 12.sp, maxLines = 1, softWrap = false, style = glow)
    }
}

@Composable
private fun Modifier.cap(color: Color) = clip(keyShape).background(color).then(if (LocalGlass.current) Modifier.border(0.5.dp, Color.White.copy(alpha = 0.22f), keyShape) else Modifier)

/** A key cap that acts when touched. Holding a repeating key repeats it. */
@Composable
fun KeyCap(
    modifier: Modifier, model: DesktopModel, label: String = "", icon: ImageVector? = null, name: String = label, state: StickyState = StickyState.Off, repeats: Boolean = false,
    /** Lies in a row that scrolls: acts when let go, so that swiping along presses nothing. */
    scrolls: Boolean = false, action: () -> Unit,
) {
    var down by remember { mutableStateOf(false) }
    val act by rememberUpdatedState(action)
    val scope = rememberCoroutineScope()
    Box(
        modifier.cap(keyColor(state, down))
            .pointerInput(repeats, scrolls) {
                awaitEachGesture {
                    awaitFirstDown()
                    down = true
                    var repeating: Job? = null
                    var pressed = false
                    fun press() { pressed = true; model.onHaptic?.invoke(Haptic.Key); act() }
                    if (!scrolls) press()
                    if (repeats) repeating = scope.launch {
                        delay(420)
                        while (true) { if (pressed) act() else press(); delay(45) }
                    }
                    val up = waitForUpOrCancellation()
                    if (up != null && !pressed) press()
                    repeating?.cancel()
                    down = false
                }
            }
            .clearAndSetSemantics {
                contentDescription = name
                role = Role.Button
                if (state != StickyState.Off) selected = true
                onClick { act(); true }
            },
    ) {
        Face(label, icon, null)
        if (state == StickyState.Locked) Box(Modifier.align(Alignment.BottomCenter).padding(bottom = 3.dp).size(12.dp, 2.dp).background(Color.White, CircleShape))
    }
}

/** Picks the page. */
@Composable
private fun KeyboardMenu(model: DesktopModel, modifier: Modifier, label: @Composable () -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box(modifier.clickable(role = Role.Button, onClickLabel = "换键盘") { open = true }, Alignment.Center) {
        label()
        // Without focus: taking it would close the system's keyboard.
        DropdownMenu(open, { open = false }, properties = PopupProperties(focusable = false)) {
            for (tab in KeyboardTab.entries) DropdownMenuItem({ Text(tab.title) }, { open = false; model.pickKeyboard(tab) })
        }
    }
}

/** Drawn here, because Android's fonts have these signs thin and off centre. */
private fun sign(name: String, draw: PathBuilder.() -> Unit) = ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f)
    .addPath(PathBuilder().apply(draw).nodes, stroke = SolidColor(Color.White), strokeLineWidth = 1.8f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round).build()

private val shiftSign = sign("shift") { moveTo(12f, 4f); lineTo(4f, 12.5f); horizontalLineTo(8.2f); verticalLineTo(19.5f); horizontalLineTo(15.8f); verticalLineTo(12.5f); horizontalLineTo(20f); close() }
private val controlSign = sign("control") { moveTo(6f, 14.5f); lineTo(12f, 8.5f); lineTo(18f, 14.5f) }

private class Sticky(val label: String, val name: String, val usage: Int, val icon: ImageVector? = null)
private val command = Sticky("⌘", "Command", Keys.LEFT_COMMAND)
private val option = Sticky("⌥", "Option", Keys.LEFT_OPTION)
private val control = Sticky("", "Control", Keys.LEFT_CONTROL, controlSign)
private val shift = Sticky("", "Shift", Keys.LEFT_SHIFT, shiftSign)

private class Arrow(val icon: ImageVector, val name: String, val usage: Int)
private val left = Arrow(Icons.AutoMirrored.Outlined.KeyboardArrowLeft, "左", Keys.LEFT)
private val down = Arrow(Icons.Outlined.KeyboardArrowDown, "下", Keys.DOWN)
private val up = Arrow(Icons.Outlined.KeyboardArrowUp, "上", Keys.UP)
private val right = Arrow(Icons.AutoMirrored.Outlined.KeyboardArrowRight, "右", Keys.RIGHT)

/** Above every keyboard page: page tabs, modifiers and the keys phones lack. */
@Composable
private fun KeyboardBar(model: DesktopModel) {
    val glass = LocalGlass.current
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 4.dp).clip(RoundedCornerShape(12.dp)).background(if (glass) Color.Black.copy(alpha = 0.25f) else Color.Transparent).height(44.dp).padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        KeyboardMenu(model, Modifier.height(36.dp).cap(keyColor())) {
            Row(Modifier.padding(start = 10.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(model.keyboard?.title.orEmpty(), color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                Icon(Icons.Outlined.UnfoldMore, null, Modifier.size(16.dp), tint = Color.White)
            }
        }
        Row(Modifier.weight(1f).horizontalScroll(rememberScrollState()), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            if (model.composing.isNotEmpty()) Text(model.composing, Modifier.padding(horizontal = 6.dp), color = Color.White, textDecoration = TextDecoration.Underline, maxLines = 1)
            for (k in listOf(command, option, control, shift)) KeyCap(Modifier.size(38.dp, 36.dp), model, k.label, k.icon, k.name, state = model.sticky[k.usage] ?: StickyState.Off, scrolls = true) { model.cycle(k.usage) }
            if (model.keyboard != KeyboardTab.Text) KeyCap(Modifier.size(46.dp, 36.dp), model, "中/英", name = "切换电脑输入法", scrolls = true) { model.switchInputSource() }
            KeyCap(Modifier.size(40.dp, 36.dp), model, "esc", scrolls = true) { model.press(Keys.ESCAPE) }
            KeyCap(Modifier.size(40.dp, 36.dp), model, "tab", scrolls = true) { model.press(Keys.TAB) }
            for (a in listOf(left, down, up, right)) KeyCap(Modifier.size(37.dp, 36.dp), model, icon = a.icon, name = a.name, repeats = true, scrolls = true) { model.press(a.usage) }
        }
        Box(Modifier.size(40.dp, 36.dp).clip(keyShape).clickable(role = Role.Button) { model.closeKeyboard() }, Alignment.Center) { Icon(Icons.Outlined.KeyboardHide, "收起键盘", tint = Color.White) }
    }
}

/**
 * The keyboard that is open: only the bar over the system's one, or the pages drawn by
 * this app. On a phone lying on its side those are low and lie over the picture like glass.
 */
@Composable
fun BoxScope.KeyboardArea(model: DesktopModel) {
    val tab = model.keyboard ?: return
    val density = LocalDensity.current
    val view = LocalView.current
    val wide = LocalConfiguration.current.screenHeightDp < 480
    // What is covered is only the picture's business while there is a picture above.
    val measured = Modifier.onGloballyPositioned { model.keyboardCovers(with(density) { (view.height - it.positionInRoot().y).toDp().value.toDouble() }) }
    val bottom = Modifier.align(Alignment.BottomCenter).fillMaxWidth()
    val cutout = Modifier.windowInsetsPadding(WindowInsets.displayCutout.only(WindowInsetsSides.Horizontal))
    val solid = MaterialTheme.colorScheme.surfaceContainer
    when {
        tab == KeyboardTab.Text -> Box(bottom.imePadding().then(measured).solid().background(if (wide) Color.Black.copy(alpha = 0.5f) else solid).then(cutout).padding(vertical = 2.dp)) { KeyboardBar(model) }
        wide -> CompositionLocalProvider(LocalGlass provides true) {
            // Between the keys as well: a near miss must not click on the computer.
            Column(bottom.then(cutout).then(measured).solid().background(Color.Black.copy(alpha = 0.14f), RoundedCornerShape(12.dp)).padding(bottom = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                if (tab == KeyboardTab.Full) FullKeyboard(model, true, 180.dp) else {
                    KeyboardBar(model)
                    ShortcutPad(model, true, 100.dp)
                }
            }
        }
        else -> Column(bottom.then(measured).solid().background(solid).then(cutout).padding(top = 4.dp, bottom = 14.dp)) {
            KeyboardBar(model)
            if (tab == KeyboardTab.Full) FullKeyboard(model, false, 260.dp) else ShortcutPad(model, false, 236.dp)
        }
    }
}

private class Shortcut(val keys: String, val name: String, val modifiers: List<Int>, val usage: Int)

private val shortcuts = run {
    val cmd = Keys.LEFT_COMMAND
    val shift = Keys.LEFT_SHIFT
    val ctrl = Keys.LEFT_CONTROL
    val opt = Keys.LEFT_OPTION
    fun key(c: Char) = Keys.stroke(c)!!.usage
    fun command(keys: String, name: String, c: Char) = Shortcut(keys, name, listOf(cmd), key(c))
    listOf(
        command("⌘C", "复制", 'c'), command("⌘V", "粘贴", 'v'), command("⌘X", "剪切", 'x'), command("⌘Z", "撤销", 'z'),
        Shortcut("⇧⌘Z", "重做", listOf(shift, cmd), key('z')), command("⌘A", "全选", 'a'), command("⌘S", "保存", 's'), command("⌘F", "查找", 'f'),
        Shortcut("⌘Tab", "切换应用", listOf(cmd), Keys.TAB), command("⌘`", "切换窗口", '`'), command("⌘W", "关闭窗口", 'w'), command("⌘Q", "退出应用", 'q'),
        command("⌘N", "新建", 'n'), command("⌘T", "新标签页", 't'), command("⌘R", "刷新", 'r'), command("⌘L", "地址栏", 'l'),
        Shortcut("⌘空格", "聚焦搜索", listOf(cmd), Keys.SPACE), Shortcut("⌃空格", "切换输入法", listOf(ctrl), Keys.SPACE), Shortcut("⌃C", "中断", listOf(ctrl), key('c')), Shortcut("⌘↩\uFE0E", "发送", listOf(cmd), Keys.RETURN),
        Shortcut("⇧⌘4", "区域截图", listOf(shift, cmd), key('4')), command("⌘,", "设置", ','), Shortcut("⌥⌘Esc", "强制退出", listOf(opt, cmd), Keys.ESCAPE), command("⌘M", "最小化", 'm'),
    ) + (1..12).map { Shortcut("F$it", "功能键", emptyList(), Keys.function(it)) }
}

@Composable
private fun ShortcutPad(model: DesktopModel, slim: Boolean, height: Dp) {
    // Scrolling through the pad must not press what the finger starts on.
    @Composable fun key(s: Shortcut, modifier: Modifier) = Box(
        modifier.cap(keyColor()).clickable(role = Role.Button) { model.onHaptic?.invoke(Haptic.Key); model.session.chord(s.modifiers, s.usage) }.clearAndSetSemantics {
            contentDescription = s.name
            role = Role.Button
            onClick { model.session.chord(s.modifiers, s.usage); true }
        },
    ) { Face(s.keys, null, s.name) }

    if (slim) {
        Column(Modifier.height(height).horizontalScroll(rememberScrollState()).padding(horizontal = 4.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
            for (row in 0..1) Row(horizontalArrangement = Arrangement.spacedBy(5.dp)) { shortcuts.filterIndexed { i, _ -> i % 2 == row }.forEach { key(it, Modifier.size(72.dp, 45.dp)) } }
        }
    } else BoxWithConstraints(Modifier.height(height)) {
        val columns = ((maxWidth - 16.dp) / 82.dp).toInt().coerceAtLeast(1)
        Column(Modifier.verticalScroll(rememberScrollState()).padding(8.dp), verticalArrangement = Arrangement.spacedBy(7.dp)) {
            shortcuts.chunked(columns).forEach { row ->
                Row(horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                    row.forEach { key(it, Modifier.weight(1f).height(48.dp)) }
                    repeat(columns - row.size) { Box(Modifier.weight(1f)) }
                }
            }
        }
    }
}

private sealed class Key(val width: Float) {
    class Letter(val low: String, val high: String, val usage: Int) : Key(1f)
    class Named(val label: String, val usage: Int, width: Float) : Key(width)
    class Picture(val icon: ImageVector, val name: String, val usage: Int, width: Float) : Key(width)
    class Held(val key: Sticky, width: Float) : Key(width)
    class Source(width: Float) : Key(width)
    class Pages(width: Float) : Key(width)
    class Close(width: Float) : Key(width)
}

private object Layout {
    private fun keys(low: String, high: String) = low.zip(high).map { (l, h) -> Key.Letter(l.toString(), h.toString(), Keys.stroke(l)!!.usage) }
    private fun letters(s: String) = keys(s, s.uppercase())
    private fun arrow(a: Arrow, width: Float = 1f) = Key.Picture(a.icon, a.name, a.usage, width)

    private val digits = keys("`1234567890-=", "~!@#$%^&*()_+")
    private val delete = Key.Picture(Icons.AutoMirrored.Outlined.Backspace, "删除", Keys.DELETE, 1.5f)
    private val top = listOf(Key.Named("tab", Keys.TAB, 1.4f)) + letters("qwertyuiop") + keys("[]\\", "{}|")
    private val home = letters("asdfghjkl") + keys(";'", ":\"") + Key.Picture(Icons.AutoMirrored.Outlined.KeyboardReturn, "回车", Keys.RETURN, 1.8f)
    private val low = listOf(Key.Held(shift, 2f)) + letters("zxcvbnm") + keys(",./", "<>?")
    private val held = listOf(Key.Held(control, 1.2f), Key.Held(option, 1.2f), Key.Held(command, 1.5f))

    val full: List<List<Key>> = listOf(
        listOf(Key.Named("esc", Keys.ESCAPE, 1.2f)) + (1..12).map { Key.Named("F$it", Keys.function(it), 1f) } + Key.Named("⌦", Keys.FORWARD_DELETE, 1.2f),
        digits + delete,
        top,
        listOf(Key.Named("caps", Keys.CAPS_LOCK, 1.7f)) + home,
        low + arrow(up) + Key.Named("↖", Keys.HOME, 1f) + Key.Named("↘", Keys.END, 1f),
        held + Key.Named("空格", Keys.SPACE, 5f) + arrow(left) + arrow(down) + arrow(right) + Key.Named("⇞", Keys.PAGE_UP, 1f) + Key.Named("⇟", Keys.PAGE_DOWN, 1f),
    )

    /** Fewer and lower rows, with the page menu and the closing key among them. */
    val slim: List<List<Key>> = listOf(
        listOf(Key.Named("esc", Keys.ESCAPE, 1.2f)) + digits + delete,
        top,
        listOf(Key.Source(1.7f)) + home,
        low + arrow(up, 1.2f) + Key.Named("⌦", Keys.FORWARD_DELETE, 1.2f),
        listOf(Key.Pages(1.6f)) + held + Key.Named("空格", Keys.SPACE, 4.4f) + arrow(left, 1.2f) + arrow(down, 1.2f) + arrow(right, 1.2f) + Key.Close(1.4f),
    )
}

/** A computer keyboard with sticky modifiers and repeating keys. */
@Composable
private fun FullKeyboard(model: DesktopModel, slim: Boolean, height: Dp) {
    val shifted = (model.sticky[Keys.LEFT_SHIFT] ?: StickyState.Off) != StickyState.Off
    Column(Modifier.fillMaxWidth().height(height).padding(4.dp), verticalArrangement = Arrangement.spacedBy(if (slim) 4.dp else 5.dp)) {
        for (row in if (slim) Layout.slim else Layout.full) Row(Modifier.weight(1f).fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            for (k in row) {
                val cap = Modifier.weight(k.width).fillMaxHeight()
                when (k) {
                    is Key.Letter -> KeyCap(cap, model, if (shifted) k.high else k.low, repeats = true) { model.press(k.usage) }
                    is Key.Named -> KeyCap(cap, model, k.label, repeats = k.usage == Keys.SPACE || k.usage == Keys.FORWARD_DELETE) { model.press(k.usage) }
                    is Key.Picture -> KeyCap(cap, model, icon = k.icon, name = k.name, repeats = k.usage != Keys.RETURN) { model.press(k.usage) }
                    is Key.Held -> KeyCap(cap, model, k.key.label, k.key.icon, k.key.name, model.sticky[k.key.usage] ?: StickyState.Off) { model.cycle(k.key.usage) }
                    is Key.Source -> KeyCap(cap, model, "中/英", name = "切换电脑输入法") { model.switchInputSource() }
                    is Key.Pages -> KeyboardMenu(model, cap.cap(keyColor())) { Box(Modifier.fillMaxSize(), Alignment.Center) { Icon(Icons.Outlined.Keyboard, "换键盘", Modifier.size(20.dp), tint = Color.White) } }
                    is Key.Close -> KeyCap(cap, model, icon = Icons.Outlined.KeyboardHide, name = "收起键盘") { model.closeKeyboard() }
                }
            }
        }
    }
}
