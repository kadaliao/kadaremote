package com.kadaliao.kadaremote.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowForward
import androidx.compose.material.icons.outlined.AddToQueue
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.SmartDisplay
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.core.AppInfo
import com.kadaliao.kadaremote.core.DevicePreferences
import com.kadaliao.kadaremote.core.RemoteSession
import com.kadaliao.kadaremote.core.overall
import com.kadaliao.kadaremote.core.SavedDevice
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
fun DevicePage(app: AppModel, id: String, back: (() -> Unit)?) {
    val devices by app.store.devices.collectAsStateWithLifecycle()
    val device = devices.firstOrNull { it.id == id } ?: return
    val open = remember { app.session(id) } ?: return
    val session = open.remote
    val link by session.link.collectAsState()
    val info by session.info.collectAsState()
    val route by session.route.collectAsState()
    val apps by session.apps.collectAsState()
    val preferences by session.preferences.collectAsState()
    val changed by session.thumbnail.collectAsState()
    var showsFiles by rememberSaveable { mutableStateOf(false) }
    var showsInfo by rememberSaveable { mutableStateOf(false) }
    var renaming by rememberSaveable { mutableStateOf(false) }
    val ready = link == RemoteSession.Link.Connected
    val canShield = info?.screens == true
    val shields = canShield && preferences.shield

    Column(Modifier.fillMaxSize().covered(showsInfo || showsFiles), horizontalAlignment = Alignment.CenterHorizontally) {
        PageBar(device.title, back) { DeviceMenu({ renaming = true }, { showsInfo = true }) { app.remove(id) } }
        Column(
            Modifier.widthIn(max = 720.dp).verticalScroll(rememberScrollState())
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)).padding(16.dp, 4.dp, 16.dp, 24.dp),
            verticalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            Group {
                ScreenPreview(rememberPicture(app.store.thumbnail(id), changed), !ready, Modifier.clickable(ready, role = Role.Button) { app.enterDesktop(id) }.semantics { contentDescription = "进入桌面" }) {
                    PreviewOverlay(app, device, session, link)
                    val r = route
                    if (ready && r != null) RouteBadge(r, Modifier.align(Alignment.BottomEnd).padding(10.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape).padding(10.dp, 5.dp))
                }
                Row(Modifier.fillMaxWidth().padding(4.dp, 6.dp).alpha(if (ready) 1f else 0.45f)) {
                    val part = Modifier.weight(1f)
                    val moving = open.files.transfers.collectAsState().value.overall
                    ActionTile(moving.title, Icons.Outlined.Folder, part, active = moving != null, enabled = ready) { showsFiles = true }
                    if (info?.terminal != null) ActionTile("终端", Icons.Outlined.Terminal, part, enabled = ready) { app.openTerminal(id) }
                    ActionTile("观看模式", Icons.Outlined.SmartDisplay, part, enabled = ready) { app.enterDesktop(id, toWatch = true) }
                    ActionTile("虚拟屏幕", Icons.Outlined.AddToQueue, part, preferences.virtual, ready) { session.change { it.copy(virtual = !it.virtual) } }
                    if (canShield) ActionTile("隐私屏", if (shields) Icons.Outlined.VisibilityOff else Icons.Outlined.Visibility, part, shields, ready) { session.change { it.copy(shield = !it.shield) } }
                }
            }
            if (ready) Choices(preferences, canShield, shields)
            if (apps.isNotEmpty()) QuickLaunch(apps, ready) { session.launch(it); app.enterDesktop(id) }
        }
    }

    (link as? RemoteSession.Link.NeedsCode)?.let { PairingCodeDialog(device.title, it.attemptsLeft, session::submit, session::cancelCode) }
    if (renaming) NameDialog("重命名", device.name, device.customName.orEmpty()) { name ->
        renaming = false
        if (name != null) app.store.update(id) { it.copy(customName = name.ifEmpty { null }) }
    }
    if (showsInfo) DeviceInfo(device, session) { showsInfo = false }
    if (showsFiles) FilesScreen(app, open) { showsFiles = false }
}

@Composable
private fun DeviceMenu(rename: () -> Unit, info: () -> Unit, remove: () -> Unit) = Box {
    var open by remember { mutableStateOf(false) }
    IconButton({ open = true }) { Icon(Icons.Outlined.MoreVert, "更多") }
    DropdownMenu(open, { open = false }) {
        DropdownMenuItem({ Text("重命名") }, { open = false; rename() }, leadingIcon = { Icon(Icons.Outlined.Edit, null) })
        DropdownMenuItem({ Text("连接信息") }, { open = false; info() }, leadingIcon = { Icon(Icons.Outlined.Info, null) })
        DropdownMenuItem({ Text("删除", color = MaterialTheme.colorScheme.error) }, { open = false; remove() }, leadingIcon = { Icon(Icons.Outlined.Delete, null, tint = MaterialTheme.colorScheme.error) })
    }
}

/** The computer's last picture, or only a colour before there is one. */
@Composable
private fun ScreenPreview(image: ImageBitmap?, dimmed: Boolean, modifier: Modifier, overlay: @Composable androidx.compose.foundation.layout.BoxScope.() -> Unit) {
    Box(modifier.fillMaxWidth().aspectRatio(1.6f).background(Brush.linearGradient(listOf(Color(0xFF335CDB), Color(0xFF1A296B)))), Alignment.Center) {
        if (image != null) Fill(image)
        if (dimmed) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)))
        overlay()
    }
}

@Composable
private fun PreviewOverlay(app: AppModel, device: SavedDevice, session: RemoteSession, link: RemoteSession.Link) {
    val scope = rememberCoroutineScope()
    var waking by remember { mutableStateOf(false) }
    when (link) {
        RemoteSession.Link.Connected -> Row(
            Modifier.background(Color.Black.copy(alpha = 0.5f), CircleShape).padding(20.dp, 11.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text("进入桌面", color = Color.White, style = MaterialTheme.typography.titleMedium)
            Icon(Icons.AutoMirrored.Outlined.ArrowForward, null, Modifier.size(19.dp), tint = Color.White)
        }
        is RemoteSession.Link.Failed -> Column(Modifier.padding(20.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(link.why, color = Color.White, style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(session::retry) { Text("重试") }
                if (device.macs.isNotEmpty()) OutlinedButton({
                    waking = true
                    scope.launch {
                        if (app.wake(device)) {
                            delay(6_000)
                            session.retry()
                        } else app.alert.value = "唤醒需要同一网络里另一台开着的电脑帮忙，现在一台都没连上。"
                        waking = false
                    }
                }, enabled = !waking, colors = ButtonDefaults.outlinedButtonColors(contentColor = Color.White, disabledContentColor = Color.White.copy(alpha = 0.6f))) { Text(if (waking) "正在唤醒" else "远程开机") }
            }
        }
        else -> CircularProgressIndicator(color = Color.White)
    }
}

/** Says what entering will do to the computer. */
@Composable
private fun Choices(p: DevicePreferences, canShield: Boolean, shields: Boolean) {
    if (!p.virtual && !shields) return
    Column(Modifier.padding(horizontal = 6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        @Composable fun note(text: String) = Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (p.virtual) note(if (p.extends && canShield) "进入桌面时，电脑会多出一块虚拟屏幕，断开后移除。" else "进入桌面时，电脑会换成一块虚拟屏幕，断开后恢复。")
        if (shields) note("进入桌面后，电脑自己的显示器会变黑" + if (p.lockAfter) "，断开时锁定电脑。" else "。")
    }
}

@Composable
private fun QuickLaunch(apps: List<AppInfo>, ready: Boolean, launch: (AppInfo) -> Unit) = Group {
    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("快速启动", style = MaterialTheme.typography.titleMedium)
        BoxWithConstraints {
            val columns = (maxWidth / 80.dp).toInt().coerceAtLeast(1)
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                apps.chunked(columns).forEach { row ->
                    Row {
                        row.forEach { a ->
                            Column(
                                Modifier.weight(1f).clip(RoundedCornerShape(12.dp)).clickable(ready, role = Role.Button) { launch(a) }.padding(vertical = 4.dp),
                                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                Box(Modifier.size(46.dp)) { rememberPicture(a.icon)?.let { Image(it, null, Modifier.fillMaxSize()) } }
                                Text(a.name, style = MaterialTheme.typography.labelSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Box(Modifier.size(4.dp).background(if (a.running) MaterialTheme.colorScheme.outline else Color.Transparent, CircleShape))
                            }
                        }
                        repeat(columns - row.size) { Box(Modifier.weight(1f)) }
                    }
                }
            }
        }
    }
}

@Composable
private fun DeviceInfo(device: SavedDevice, session: RemoteSession, close: () -> Unit) {
    val info by session.info.collectAsState()
    val route by session.route.collectAsState()
    BackHandler(onBack = close)
    Column(Modifier.fillMaxSize().solid().background(MaterialTheme.colorScheme.background), horizontalAlignment = Alignment.CenterHorizontally) {
        PageBar("连接信息", close, closes = true)
        Column(
            Modifier.widthIn(max = 640.dp).verticalScroll(rememberScrollState()).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)).padding(16.dp, 4.dp, 16.dp, 24.dp),
            verticalArrangement = Arrangement.spacedBy(24.dp),
        ) {
            Group {
                InfoRow("名称", device.name)
                InfoRow("型号", device.model)
                InfoRow("系统", device.os)
                route?.let { InfoRow("连接方式", it.detail) }
                info?.let { InfoRow("KadaRemote 版本", it.appVersion) }
            }
            Group("地址") { device.addresses.forEach { InfoRow(it, "") } }
            if (device.key != null) Group("身份指纹", "和电脑“本机”页里显示的一致，就说明连的是同一台电脑。") {
                Text(device.print.orEmpty(), Modifier.padding(16.dp, 12.dp), fontWeight = FontWeight.Medium, fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace)
            }
        }
    }
}
