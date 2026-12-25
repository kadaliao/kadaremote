package com.kadaliao.kadaremote.desktop

import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.VectorConverter
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.displayCutoutPadding
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.KeyboardTab
import com.kadaliao.kadaremote.MainActivity
import com.kadaliao.kadaremote.core.MouseButton
import com.kadaliao.kadaremote.core.PointerMode
import com.kadaliao.kadaremote.core.RemoteSession
import com.kadaliao.kadaremote.core.Route
import com.kadaliao.kadaremote.core.SessionStats
import com.kadaliao.kadaremote.core.SystemAction
import com.kadaliao.kadaremote.ui.FilesScreen
import com.kadaliao.kadaremote.ui.NoticeDialog
import com.kadaliao.kadaremote.ui.Signal
import com.kadaliao.kadaremote.ui.rememberPicture
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/** The controls that float over the remote desktop. The desktop itself is a [DesktopView] below them. */
@Composable
fun DesktopScreen(app: AppModel, model: DesktopModel) {
    val activity = LocalActivity.current as MainActivity
    val session = model.session
    val view = remember(model) { DesktopView(activity, model) }
    val stream by session.stream.collectAsState()
    val videoSize by session.videoSize.collectAsState()
    val locked by session.screenLocked.collectAsState()
    val notice by session.notice.collectAsState()
    val link by session.link.collectAsState()

    fun leave() = view.capture { app.leaveDesktop(it) }

    DisposableEffect(view) {
        activity.stage.addView(view)
        activity.immersive(true)
        if (model.opensInLandscape && activity.isPortrait) activity.turn(landscape = true)
        onDispose {
            activity.immersive(false)
            activity.stage.removeView(view)
        }
    }
    LaunchedEffect(model.keyboard) { view.edit(model.keyboard == KeyboardTab.Text) }
    // An attached keyboard types on the computer again once nothing lies over it.
    LaunchedEffect(model.panelOpen, model.filesOpen) { if (!model.panelOpen && !model.filesOpen) view.requestFocus() }
    LaunchedEffect(stream) { if (stream == RemoteSession.Stream.Live) model.checkDisplay() }
    LaunchedEffect(link) { if (link is RemoteSession.Link.NeedsCode) leave() }
    LaunchedEffect(session) {
        launch { session.shielded.drop(1).collect { if (it) model.say("隐私屏已打开，电脑的显示器是黑的") } }
        var before: Route? = null
        session.route.collect { now ->
            if (now != null && before.let { it != null && it.kind != now.kind }) model.say(if (now.kind == Route.Kind.relay) "直连断了，改走中转" else "已经打通直连")
            if (now != null) before = now
        }
    }
    // The way back is through what lies on top; it never drops the connection by accident.
    BackHandler { if (model.panelOpen) model.panelOpen = false else if (model.keyboard != null) model.closeKeyboard() else model.panelOpen = true }

    if (model.inSmallWindow) return
    Box(Modifier.fillMaxSize()) {
        if (stream == RemoteSession.Stream.Starting || stream != RemoteSession.Stream.Off && videoSize.isEmpty) Opening(app, session, ::leave)
        if (stream == RemoteSession.Stream.Interrupted && !videoSize.isEmpty) Reconnecting(::leave)
        if (model.pointerMode == PointerMode.Pointer && model.settings.showsMouseButtons && model.keyboard == null) MouseButtons(model)
        KeyboardArea(model)
        ControlOverlay(app, model, activity, ::leave)
        if (locked && stream == RemoteSession.Stream.Live && model.keyboard == null && !model.panelOpen) LockedHint {
            // Wakes the login screen and puts the caret in its password field.
            session.perform(SystemAction.wakeDisplay)
            model.openKeyboard()
        }
        model.toast?.let { Banner { Text(it, color = Color.White, style = MaterialTheme.typography.bodyMedium) } }
    }
    val open = app.selected.collectAsState().value?.let { app.session(it.id) }
    if (model.filesOpen && open != null) FilesScreen(app, open) { model.filesOpen = false }
    notice?.let { why ->
        NoticeDialog(why) {
            session.notice.value = null
            if (session.stream.value == RemoteSession.Stream.Off) leave()
        }
    }
    val alert by app.alert.collectAsState()
    alert?.let { NoticeDialog(it) { app.alert.value = null } }
}

@Composable
private fun Opening(app: AppModel, session: RemoteSession, leave: () -> Unit) {
    val info by session.info.collectAsState()
    Box(Modifier.fillMaxSize().background(Color.Black), Alignment.Center) {
        rememberPicture(app.store.thumbnail(session.deviceID))?.let { Image(it, null, Modifier.fillMaxSize().blur(14.dp).alpha(0.4f)) }
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
            CircularProgressIndicator(color = Color.White)
            Text("正在进入 ${info?.name ?: "桌面"}", color = Color.White.copy(alpha = 0.85f))
            FilledTonalButton(leave) { Text("取消") }
        }
    }
}

/** Says something at the top without being in the way of a finger, unless there is something to press. */
@Composable
private fun BoxScope.Banner(modifier: Modifier = Modifier, content: @Composable () -> Unit) = Row(
    Modifier.align(Alignment.TopCenter).displayCutoutPadding().padding(top = 14.dp, start = 60.dp, end = 60.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.72f)).then(modifier).padding(16.dp, 9.dp),
    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
) { content() }

@Composable
private fun BoxScope.Reconnecting(leave: () -> Unit) = Banner {
    CircularProgressIndicator(Modifier.size(18.dp), color = Color.White, strokeWidth = 2.dp)
    Text("网络断开，正在重连", color = Color.White, style = MaterialTheme.typography.bodyMedium)
    FilledTonalButton(leave, contentPadding = ButtonDefaults.TextButtonContentPadding, modifier = Modifier.heightIn(max = 34.dp)) { Text("退出") }
}

@Composable
private fun BoxScope.LockedHint(unlock: () -> Unit) = Button(unlock, Modifier.align(Alignment.TopCenter).displayCutoutPadding().padding(top = 14.dp)) {
    Icon(Icons.Filled.Lock, null, Modifier.size(18.dp))
    Text("电脑已锁屏，点这里输入密码解锁", Modifier.padding(start = 8.dp))
}

/** The draggable ball and the panel it opens. */
@Composable
private fun ControlOverlay(app: AppModel, model: DesktopModel, activity: MainActivity, leave: () -> Unit) {
    val settings = app.settings
    BoxWithConstraints(Modifier.fillMaxSize().displayCutoutPadding()) {
        val portrait = maxHeight > maxWidth
        val right = settings.ballOnRight
        if (model.panelOpen) Box(Modifier.fillMaxSize().pointerInput(Unit) { awaitEachGesture { awaitFirstDown(); if (waitForUpOrCancellation() != null) model.panelOpen = false } })
        if (!model.panelOpen && model.keyboard == null) Ball(model, maxWidth.value, maxHeight.value)
        val sideways = { width: Int -> if (right) width else -width }
        AnimatedVisibility(
            model.panelOpen, Modifier.align(if (portrait) Alignment.BottomCenter else if (right) Alignment.CenterEnd else Alignment.CenterStart),
            enter = fadeIn() + if (portrait) slideInVertically { it } else slideInHorizontally(initialOffsetX = sideways),
            exit = fadeOut() + if (portrait) slideOutVertically { it } else slideOutHorizontally(targetOffsetX = sideways),
        ) {
            val shape = if (portrait) Modifier.fillMaxWidth().heightIn(max = maxHeight * 0.62f) else Modifier.width(minOf(390.dp, maxWidth * 0.52f)).fillMaxHeight()
            ControlPanel(model, activity, leave, Modifier.padding(8.dp).then(shape))
        }
    }
}

@Composable
private fun Ball(model: DesktopModel, width: Float, height: Float) {
    val settings = model.settings
    val density = LocalDensity.current.density
    val scope = rememberCoroutineScope()
    val drag = remember { Animatable(Offset.Zero, Offset.VectorConverter) }
    var dragging by remember { mutableStateOf(false) }
    val stats by model.session.stats.collectAsState()
    val route by model.session.route.collectAsState()
    val stream by model.session.stream.collectAsState()
    val size = 48f
    val x = if (settings.ballOnRight) width - size - 6 else 6f
    val y = (settings.ballHeight * height).coerceIn(40f, maxOf(40f, height - 40)) - size / 2

    Box(
        Modifier.offset { IntOffset((x * density + drag.value.x).roundToInt(), (y * density + drag.value.y).roundToInt()) }.size(size.dp)
            .alpha(if (dragging) 1f else 0.7f)
            .pointerInput(width, height) {
                detectDragGestures(
                    onDragStart = { dragging = true },
                    onDragCancel = { dragging = false; scope.launch { drag.animateTo(Offset.Zero) } },
                    onDragEnd = {
                        dragging = false
                        // To the edge that is nearer, from where the finger let go.
                        val atX = (if (settings.ballOnRight) width - size - 6 else 6f) + drag.value.x / density
                        val atY = (settings.ballHeight * height).coerceIn(40f, maxOf(40f, height - 40)) + drag.value.y / density
                        settings.ballOnRight = atX + size / 2 > width / 2
                        settings.ballHeight = (atY / height).coerceIn(0.06f, 0.94f)
                        val newX = if (settings.ballOnRight) width - size - 6 else 6f
                        val newY = (settings.ballHeight * height).coerceIn(40f, maxOf(40f, height - 40))
                        scope.launch {
                            drag.snapTo(Offset((atX - newX) * density, (atY - newY) * density))
                            drag.animateTo(Offset.Zero)
                        }
                    },
                ) { change, d -> change.consume(); scope.launch { drag.snapTo(drag.value + d) } }
            }
            .clip(CircleShape).clickable(role = Role.Button) { model.panelOpen = true }
            .clearAndSetSemantics {
                contentDescription = "控制中心"
                role = Role.Button
                onClick { model.panelOpen = true; true }
            },
        Alignment.Center,
    ) { BallFace(stats, route, stream == RemoteSession.Stream.Live) }
}

@Composable
private fun BoxScope.BallFace(stats: SessionStats, route: Route?, live: Boolean) {
    val color = if (!live) Color.Gray else if (stats.latency < 60) Signal.good else if (stats.latency < 130) Signal.fair else Signal.bad
    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.6f), CircleShape).border(1.dp, Color.White.copy(alpha = 0.35f), CircleShape))
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        Text(if (live && stats.latency > 0) "${stats.latency}" else "–", color = Color.White, fontSize = 14.sp, lineHeight = 16.sp, fontWeight = FontWeight.SemiBold)
        Text(if (live && route != null) route.title else "ms", color = if (live && route?.kind == Route.Kind.relay) Signal.warn else Color.White.copy(alpha = 0.75f), fontSize = 9.sp, lineHeight = 11.sp)
    }
    Box(Modifier.align(Alignment.TopEnd).padding(5.dp).size(7.dp).background(color, CircleShape))
}

/** Left and right buttons that can be held while another finger moves the pointer. */
@Composable
private fun BoxScope.MouseButtons(model: DesktopModel) {
    @Composable fun button(title: String, button: MouseButton, modifier: Modifier) {
        var down by remember { mutableStateOf(false) }
        Box(
            modifier.fillMaxHeight().clip(RoundedCornerShape(14.dp)).background(if (down) MaterialTheme.colorScheme.primary.copy(alpha = 0.85f) else Color.Black.copy(alpha = 0.45f))
                .border(1.dp, Color.White.copy(alpha = 0.25f), RoundedCornerShape(14.dp))
                .pointerInput(Unit) {
                    awaitEachGesture {
                        awaitFirstDown()
                        down = true
                        model.hold(button, true)
                        try { do { val more = awaitPointerEvent().changes.any { it.pressed } } while (more) } finally { down = false; model.hold(button, false) }
                    }
                }
                .clearAndSetSemantics {
                    contentDescription = title
                    role = Role.Button
                    onClick { model.hold(button, true); model.hold(button, false); true }
                },
            Alignment.Center,
        ) { Text(title, color = Color.White, style = MaterialTheme.typography.labelLarge) }
    }
    Row(Modifier.align(Alignment.BottomCenter).padding(bottom = 12.dp).size(256.dp, 52.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        button("左键", MouseButton.Left, Modifier.weight(1f))
        button("中键", MouseButton.Middle, Modifier.width(54.dp))
        button("右键", MouseButton.Right, Modifier.weight(1f))
    }
}
