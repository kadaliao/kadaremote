package com.kadaliao.kadaremote.terminal

import android.view.KeyEvent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.ContentPaste
import androidx.compose.material.icons.outlined.HighlightOff
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.KeyboardArrowUp
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material.icons.outlined.TextDecrease
import androidx.compose.material.icons.outlined.TextIncrease
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.core.RemoteTerminal
import com.kadaliao.kadaremote.ui.PageBar
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** A shell on the computer, without its desktop. */
@Composable
fun TerminalScreen(app: AppModel, bridge: TerminalBridge) {
    val terminal = bridge.terminal
    val state by terminal.state.collectAsState()
    val context = LocalContext.current
    val pad = remember(bridge) { TerminalPad(context, bridge) }
    var asksToEnd by remember { mutableStateOf(false) }
    val hasShell = state == RemoteTerminal.State.Open || state == RemoteTerminal.State.Interrupted
    // On a phone lying on its side every line counts: the key bar takes over from the title bar.
    val low = LocalConfiguration.current.screenHeightDp < 480
    val leave = { pad.hideKeyboard(); app.leaveTerminal() }

    LaunchedEffect(state) { if (state == RemoteTerminal.State.Open) pad.showKeyboard() }
    BackHandler(onBack = leave)

    Column(Modifier.fillMaxSize().background(Color.Black)) {
        val menu = @Composable { TerminalMenu(app, bridge, state == RemoteTerminal.State.Open) { asksToEnd = true } }
        if (!low || !hasShell) Box(Modifier.background(MaterialTheme.colorScheme.surfaceContainer)) {
            PageBar(bridge.name, leave, closes = true, subtitle = bridge.title.takeIf { it.isNotEmpty() && state == RemoteTerminal.State.Open }) { menu() }
        }
        val sides = WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + if (low && hasShell) WindowInsetsSides.Top else WindowInsetsSides.Horizontal)
        Box(Modifier.weight(1f).fillMaxWidth()) {
            AndroidView({ pad }, Modifier.fillMaxSize().windowInsetsPadding(sides).padding(horizontal = 4.dp)) { it.setFont(app.settings.terminalFont) }
            Status(terminal, state, low, leave)
        }
        if (hasShell) Box(Modifier.background(MaterialTheme.colorScheme.surfaceContainer).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal))) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (low) TextButton(leave) { Text("完成") }
                TerminalKeys(bridge, pad, Modifier.weight(1f))
                if (low) menu()
            }
        }
    }
    if (asksToEnd) AlertDialog(
        { asksToEnd = false }, { TextButton({ asksToEnd = false; terminal.end() }) { Text("结束终端", color = MaterialTheme.colorScheme.error) } },
        title = { Text("结束终端？") }, text = { Text("里面正在运行的命令也会停止。只是离开的话点左上角的关闭，命令会继续运行。") },
        dismissButton = { TextButton({ asksToEnd = false }) { Text("取消") } },
    )
}

@Composable
private fun TerminalMenu(app: AppModel, bridge: TerminalBridge, isOpen: Boolean, end: () -> Unit) = Box {
    var open by remember { mutableStateOf(false) }
    fun font(by: Int) { app.settings.terminalFont = (app.settings.terminalFont + by).coerceIn(9f, 24f) }
    IconButton({ open = true }) { Icon(Icons.Outlined.MoreVert, "终端选项") }
    DropdownMenu(open, { open = false }) {
        DropdownMenuItem({ Text("粘贴") }, { open = false; bridge.paste() }, leadingIcon = { Icon(Icons.Outlined.ContentPaste, null) })
        Row(Modifier.padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton({ font(-1) }) { Icon(Icons.Outlined.TextDecrease, "缩小") }
            Text("字号 ${app.settings.terminalFont.toInt()}", Modifier.weight(1f), textAlign = TextAlign.Center)
            IconButton({ font(1) }) { Icon(Icons.Outlined.TextIncrease, "放大") }
        }
        DropdownMenuItem({ Text("结束终端") }, { open = false; end() }, enabled = isOpen, leadingIcon = { Icon(Icons.Outlined.HighlightOff, null) })
    }
}

/** The keys phones lack. They act when let go, so that swiping along the bar presses nothing. */
@Composable
private fun TerminalKeys(bridge: TerminalBridge, pad: TerminalPad, modifier: Modifier) {
    val shown = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    Row(modifier.height(48.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).horizontalScroll(rememberScrollState()).padding(horizontal = 6.dp), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            Cap("esc") { bridge.press("\u001b") }
            Cap("tab") { bridge.press("\t") }
            Cap("ctrl", active = bridge.control) { bridge.control = !bridge.control }
            Cap("⌃C", "Control C") { bridge.press("\u0003") }
            Cap("", "左", Icons.AutoMirrored.Outlined.KeyboardArrowLeft, repeats = true) { bridge.press(KeyEvent.KEYCODE_DPAD_LEFT) }
            Cap("", "下", Icons.Outlined.KeyboardArrowDown, repeats = true) { bridge.press(KeyEvent.KEYCODE_DPAD_DOWN) }
            Cap("", "上", Icons.Outlined.KeyboardArrowUp, repeats = true) { bridge.press(KeyEvent.KEYCODE_DPAD_UP) }
            Cap("", "右", Icons.AutoMirrored.Outlined.KeyboardArrowRight, repeats = true) { bridge.press(KeyEvent.KEYCODE_DPAD_RIGHT) }
            for (c in listOf("-", "/", "|", "~", "*", "$", "&")) Cap(c) { bridge.press(c) }
            Cap("⌃D", "Control D") { bridge.press("\u0004") }
            Cap("⌃Z", "Control Z") { bridge.press("\u001a") }
        }
        IconButton({ if (shown) pad.hideKeyboard() else pad.showKeyboard() }) { Icon(Icons.Outlined.Keyboard, "显示或收起键盘") }
    }
}

@Composable
private fun Cap(label: String, name: String = label, icon: ImageVector? = null, active: Boolean = false, repeats: Boolean = false, action: () -> Unit) {
    var down by remember { mutableStateOf(false) }
    val act by rememberUpdatedState(action)
    val scope = rememberCoroutineScope()
    Box(
        Modifier.height(36.dp).widthIn(min = 40.dp).clip(RoundedCornerShape(7.dp))
            .background(if (active) MaterialTheme.colorScheme.primary else if (down) MaterialTheme.colorScheme.outline else MaterialTheme.colorScheme.surfaceContainerHighest)
            .pointerInput(repeats) {
                awaitEachGesture {
                    awaitFirstDown()
                    down = true
                    var done = false
                    val repeating: Job? = if (repeats) scope.launch { delay(420); while (true) { done = true; act(); delay(60) } } else null
                    if (waitForUpOrCancellation() != null && !done) act()
                    repeating?.cancel()
                    down = false
                }
            }
            .clearAndSetSemantics {
                contentDescription = name
                role = Role.Button
                selected = active
                onClick { act(); true }
            },
        Alignment.Center,
    ) {
        if (icon != null) Icon(icon, null, Modifier.size(20.dp)) else Text(label, fontSize = if (label.length > 2) 13.sp else 16.sp, fontWeight = FontWeight.Medium)
    }
}

/** Lies over the terminal while there is no connection or no shell. */
@Composable
private fun BoxScope.Status(terminal: RemoteTerminal, state: RemoteTerminal.State, low: Boolean, leave: () -> Unit) {
    when (state) {
        RemoteTerminal.State.Open -> {}
        RemoteTerminal.State.Connecting -> Column(Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
            CircularProgressIndicator(color = Color.White)
            Text("正在打开终端", color = Color.White.copy(alpha = 0.85f))
        }
        is RemoteTerminal.State.Locked -> PasswordCard(terminal, state.why, low, leave)
        RemoteTerminal.State.Interrupted -> Row(
            Modifier.align(Alignment.TopCenter).padding(top = 12.dp).background(Color.Black.copy(alpha = 0.7f), CircleShape).border(1.dp, Color.White.copy(alpha = 0.2f), CircleShape).padding(14.dp, 8.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            CircularProgressIndicator(Modifier.size(16.dp), color = Color.White, strokeWidth = 2.dp)
            Text("网络断开，正在重连", color = Color.White)
        }
        is RemoteTerminal.State.Ended -> Ending(Icons.Outlined.Terminal, state.why, "再开一个", terminal, leave)
        is RemoteTerminal.State.Failed -> Ending(Icons.Outlined.WarningAmber, state.why, "重试", terminal, leave)
    }
}

@Composable
private fun BoxScope.Card(padding: Int = 24, content: @Composable () -> Unit) = Column(
    Modifier.align(Alignment.Center).windowInsetsPadding(WindowInsets.ime).padding(horizontal = 24.dp).widthIn(max = 360.dp).fillMaxWidth()
        .background(Color(0xFF212121), RoundedCornerShape(20.dp)).border(1.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(20.dp)).padding(padding.dp),
    horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy((padding * 2 / 3).dp),
) { content() }

@Composable
private fun BoxScope.Ending(icon: ImageVector, why: String, again: String, terminal: RemoteTerminal, leave: () -> Unit) = Card {
    Icon(icon, null, Modifier.size(36.dp), tint = Color.White.copy(alpha = 0.7f))
    Text(why, color = Color.White, textAlign = TextAlign.Center)
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        OutlinedButton(leave) { Text("关闭") }
        Button(terminal::restart) { Text(again) }
    }
}

/** The computer checks its login password before it opens a terminal. */
@Composable
private fun BoxScope.PasswordCard(terminal: RemoteTerminal, wrong: String?, low: Boolean, leave: () -> Unit) {
    var password by remember { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    fun open() {
        if (password.isEmpty()) return
        terminal.unlock(password)
        password = ""
    }
    // Beside the keyboard of a phone on its side there is hardly any room.
    Card(if (low) 12 else 24) {
        if (!low) {
            Icon(Icons.Outlined.Lock, null, Modifier.size(34.dp), tint = Color.White.copy(alpha = 0.7f))
            Text("输入这台电脑的登录密码", color = Color.White)
        }
        OutlinedTextField(
            password, { password = it }, Modifier.fillMaxWidth().focusRequester(focus), singleLine = true, placeholder = { Text(if (low) "这台电脑的登录密码" else "登录密码") },
            visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Go), keyboardActions = KeyboardActions { open() },
        )
        if (wrong != null) Text(wrong, color = MaterialTheme.colorScheme.error, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyMedium)
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            OutlinedButton(leave) { Text("关闭") }
            Button(::open, enabled = password.isNotEmpty()) { Text("打开") }
        }
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}
