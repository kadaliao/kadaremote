package com.kadaliao.kadaremote.desktop

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AddToQueue
import androidx.compose.material.icons.outlined.Apps
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ContentPaste
import androidx.compose.material.icons.outlined.DesktopMac
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MoveDown
import androidx.compose.material.icons.outlined.PictureInPictureAlt
import androidx.compose.material.icons.outlined.ScreenRotation
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.TouchApp
import androidx.compose.material.icons.outlined.UnfoldMore
import androidx.compose.material.icons.outlined.ViewCarousel
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material.icons.outlined.Wallpaper
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.kadaliao.kadaremote.MainActivity
import com.kadaliao.kadaremote.core.FittedText
import com.kadaliao.kadaremote.core.PointerMode
import com.kadaliao.kadaremote.core.QualityLevel
import com.kadaliao.kadaremote.core.Route
import com.kadaliao.kadaremote.core.SystemAction
import com.kadaliao.kadaremote.core.VirtualSize
import com.kadaliao.kadaremote.core.overall
import com.kadaliao.kadaremote.ui.ActionTile
import com.kadaliao.kadaremote.ui.Gap
import com.kadaliao.kadaremote.ui.RouteBadge
import com.kadaliao.kadaremote.ui.Segments
import com.kadaliao.kadaremote.ui.Signal
import com.kadaliao.kadaremote.ui.SwitchRow
import com.kadaliao.kadaremote.ui.solid
import com.kadaliao.kadaremote.ui.title
import java.util.Locale

@Composable
fun ControlPanel(model: DesktopModel, activity: MainActivity, leave: () -> Unit, modifier: Modifier) {
    val session = model.session
    val info by session.info.collectAsState()
    val route by session.route.collectAsState()
    val stats by session.stats.collectAsState()
    Column(modifier.clip(RoundedCornerShape(22.dp)).solid().background(MaterialTheme.colorScheme.surfaceContainer.copy(alpha = 0.97f))) {
        Row(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceContainerHigh).padding(16.dp, 8.dp, 10.dp, 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(info?.name ?: "电脑", style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Faint("延迟 ${stats.latency} 毫秒")
                    route?.let { RouteBadge(it) }
                }
            }
            TextButton(leave, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) {
                Icon(Icons.Outlined.Close, null, Modifier.size(18.dp))
                Gap(4)
                Text("断开")
            }
        }
        Column(Modifier.verticalScroll(rememberScrollState()).padding(14.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
            QuickActions(model, activity)
            Section("操作方式") { Handling(model) }
            Section("屏幕") { Screens(model) }
            Section("画质") { Quality(model) }
            Section("剪贴板与文件") { Transferring(model) }
            route?.let { Faint(it.detail + if (it.kind == Route.Kind.relay) "。延迟会高一些，Tailscale 会继续尝试直连。" else "") }
            if (info?.canControl == false) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Outlined.WarningAmber, null, Modifier.size(18.dp), tint = Signal.fair)
                Text("电脑没有给 KadaRemote 辅助功能权限，只能看不能操作。", style = MaterialTheme.typography.bodySmall, color = Signal.fair)
            }
            val rate = if (stats.kbps >= 1000) String.format(Locale.ROOT, "%.1f Mbps", stats.kbps / 1000.0) else "${stats.kbps} Kbps"
            Faint("${stats.width}×${stats.height}  ${stats.fps} 帧  $rate  往返 ${stats.rtt} 毫秒  丢包 ${String.format(Locale.ROOT, "%.1f", stats.lossPermille / 10.0)}%")
        }
    }
}

@Composable
private fun Faint(text: String) = Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

@Composable
private fun Section(title: String, content: @Composable () -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
    Text(title, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
    content()
}

private class Tile(val title: String, val icon: ImageVector, val active: Boolean = false, val act: () -> Unit)

@Composable
private fun QuickActions(model: DesktopModel, activity: MainActivity) {
    val session = model.session
    val info by session.info.collectAsState()
    val shielded by session.shielded.collectAsState()
    val viewOnly by session.viewOnly.collectAsState()
    val video by session.videoSize.collectAsState()
    val tiles = buildList {
        add(Tile("键盘", Icons.Outlined.Keyboard) { model.openKeyboard() })
        if (info?.canCreateDisplay != false) add(Tile("虚拟屏幕", Icons.Outlined.AddToQueue, model.isVirtual) { model.useVirtual(!model.isVirtual) })
        if (model.hasScreenChoices) add(Tile("隐私屏", if (shielded) Icons.Outlined.VisibilityOff else Icons.Outlined.Visibility, shielded) { session.setShield(!shielded) })
        add(Tile("显示桌面", Icons.Outlined.Wallpaper) { session.perform(SystemAction.showDesktop) })
        add(Tile("调度中心", Icons.Outlined.ViewCarousel) { session.perform(SystemAction.missionControl) })
        add(Tile("启动台", Icons.Outlined.Apps) { session.perform(SystemAction.launchpad) })
        add(Tile("聚焦搜索", Icons.Outlined.Search) { session.perform(SystemAction.spotlight); model.openKeyboard() })
        if (model.isPhone) add(Tile("旋转", Icons.Outlined.ScreenRotation) { activity.turn(activity.isPortrait); model.panelOpen = false })
        if (activity.hasSmallWindow) add(Tile("小窗", Icons.Outlined.PictureInPictureAlt) { activity.shrink(video) })
        add(Tile("锁屏", Icons.Outlined.Lock) { session.perform(SystemAction.lockScreen); model.panelOpen = false })
        add(Tile(if (viewOnly) "仅观看中" else "仅观看", Icons.Outlined.TouchApp, viewOnly) { session.setViewOnly(!viewOnly) })
    }
    Column {
        tiles.chunked(4).forEach { row ->
            Row {
                row.forEach { ActionTile(it.title, it.icon, Modifier.weight(1f), it.active, action = it.act) }
                repeat(4 - row.size) { Box(Modifier.weight(1f)) }
            }
        }
    }
}

@Composable
private fun Handling(model: DesktopModel) {
    Segments(PointerMode.entries, model.pointerMode, { it.title }) { model.pointerMode = it }
    if (model.pointerMode == PointerMode.Pointer) {
        Faint("屏幕当触控板用，手指移动电脑的光标。适合要点得特别准的时候。")
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            Text("光标速度", style = MaterialTheme.typography.bodyMedium)
            Slider(model.pointerSpeed, { model.pointerSpeed = it }, Modifier.weight(1f), valueRange = 0.5f..2.5f)
        }
        SwitchRow("显示鼠标按键", model.settings.showsMouseButtons) { model.settings.showsMouseButtons = it }
    } else {
        Faint("点哪里就按哪里，滑动推着内容走，滑块和窗口标题栏直接拖。竖着拿时左右滑是移动画面，捏合可以看全貌。长按是右键，长按后拖动可以选文字、搬东西。")
        SwitchRow("点输入框时自动弹出键盘", model.settings.keyboardFollowsTaps) { model.settings.keyboardFollowsTaps = it }
    }
}

@Composable
private fun Screens(model: DesktopModel) {
    val session = model.session
    val info by session.info.collectAsState()
    val displays by session.displays.collectAsState()
    val current by session.currentDisplay.collectAsState()
    val shielded by session.shielded.collectAsState()
    val preferences by session.preferences.collectAsState()
    if (displays.size > 1) Column {
        displays.forEach { d ->
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).clickable(role = Role.RadioButton) { model.show(d) }.padding(vertical = 9.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(if (d.isVirtual) Icons.Outlined.AddToQueue else Icons.Outlined.DesktopMac, null, Modifier.size(20.dp))
                Text(d.name, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Faint("${d.width}×${d.height}")
                if (d.isMain) Text("主屏", Modifier.background(MaterialTheme.colorScheme.surfaceContainerHighest, CircleShape).padding(6.dp, 2.dp), style = MaterialTheme.typography.labelSmall)
                Box(Modifier.weight(0.01f))
                if (d.id == current) Icon(Icons.Outlined.Check, "正在看", Modifier.size(20.dp), tint = MaterialTheme.colorScheme.primary)
            }
        }
    }
    if (info?.canCreateDisplay != false) {
        SwitchRow("虚拟屏幕", model.isVirtual, "电脑多出一块只有远程看得到的屏幕，断开后自动移除。") { model.useVirtual(it) }
        if (model.isVirtual) VirtualOptions(model)
    }
    if (model.hasScreenChoices) {
        SwitchRow("隐私屏", shielded, "电脑自己的显示器变黑，旁边的人看不到你在做什么。") { session.setShield(it) }
        if (preferences.shield) SwitchRow("断开后锁定电脑", preferences.lockAfter, "关掉的话，断开后显示器会直接露出桌面。") { on -> session.change { it.copy(lockAfter = on) } }
    }
}

@Composable
private fun VirtualOptions(model: DesktopModel) {
    val preferences by model.session.preferences.collectAsState()
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text("大小", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        Box {
            var open by remember { mutableStateOf(false) }
            TextButton({ open = true }) {
                Text(preferences.virtualSize.title)
                Icon(Icons.Outlined.UnfoldMore, null, Modifier.size(18.dp))
            }
            DropdownMenu(open, { open = false }) { for (size in VirtualSize.entries) DropdownMenuItem({ Text(size.title) }, { open = false; model.setVirtualSize(size) }) }
        }
    }
    if (preferences.virtualSize.isShaped) Segments(FittedText.entries, preferences.fittedText, { it.title }) { model.setText(it) }
    if (model.hasScreenChoices) {
        val extends = preferences.extends
        Segments(listOf(false, true), extends, { if (it) "当扩展屏" else "只用它" }) { model.setExtends(it) }
        Faint(if (extends) "电脑原来的显示器照常使用，点上面的列表在几块屏幕之间切换。" else "窗口都在这块屏幕上，电脑原来的显示器跟着显示同样的画面。")
        if (extends) FilledTonalButton({ model.session.perform(SystemAction.bringWindow); model.panelOpen = false }) {
            Icon(Icons.Outlined.MoveDown, null, Modifier.size(18.dp))
            Gap(8)
            Text("把最前面的窗口移到正在看的屏幕")
        }
    }
}

@Composable
private fun Quality(model: DesktopModel) {
    val session = model.session
    val preferences by session.preferences.collectAsState()
    Segments(QualityLevel.entries, preferences.quality, { it.title }) { q -> session.change { it.copy(quality = q) } }
    Faint(preferences.quality.detail)
    Segments(listOf(30, 60, 120), preferences.fps, { "$it 帧" }) { f -> session.change { it.copy(fps = f) } }
    SwitchRow("播放电脑声音", preferences.audio) { on -> session.change { it.copy(audio = on) } }
}

@Composable
private fun Transferring(model: DesktopModel) {
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        FilledTonalButton({ model.paste() }, Modifier.weight(1f)) {
            Icon(Icons.Outlined.ContentPaste, null, Modifier.size(18.dp))
            Gap(8)
            Text("粘贴到电脑", maxLines = 1)
        }
        FilledTonalButton({ model.filesOpen = true; model.panelOpen = false }, Modifier.weight(1f)) {
            Icon(Icons.Outlined.Folder, null, Modifier.size(18.dp))
            Gap(8)
            Text(model.files.transfers.collectAsState().value.overall.title, maxLines = 1)
        }
    }
    SwitchRow("电脑上复制的内容同步到这里", model.settings.syncsClipboard) { model.settings.syncsClipboard = it }
}
