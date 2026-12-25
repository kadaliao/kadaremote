package com.kadaliao.kadaremote.ui

import android.content.Intent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.DesktopMac
import androidx.compose.material.icons.outlined.Devices
import androidx.compose.material.icons.outlined.LaptopMac
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material.icons.outlined.WifiOff
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.core.DiscoveredDevice
import com.kadaliao.kadaremote.core.LocalNetwork
import com.kadaliao.kadaremote.core.Reachability
import com.kadaliao.kadaremote.core.SavedDevice
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The list of computers, and beside it, or over it on a phone, the page of the one picked. */
@Composable
fun HomeScreen(app: AppModel) {
    val visit by app.selected.collectAsState()
    var adding by rememberSaveable { mutableStateOf(false) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var onTailnet by remember { mutableStateOf(LocalNetwork.hasTailnetAddress) }

    LaunchedEffect(Unit) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            app.discovery.start()
            try {
                while (true) {
                    onTailnet = LocalNetwork.hasTailnetAddress
                    app.store.refresh()
                    app.discovery.probe(app.knownPeers)
                    delay(12_000)
                }
            } finally { app.discovery.stop() }
        }
    }
    // A link or a QR code opened a computer.
    LaunchedEffect(visit) { if (visit != null) adding = false }

    Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
        BoxWithConstraints(Modifier.fillMaxSize().covered(adding)) {
            val wide = maxWidth >= 720.dp
            val page = visit
            if (wide) {
                Row {
                    Box(Modifier.width(360.dp).fillMaxHeight()) { DeviceList(app, onTailnet, page?.id) { adding = true } }
                    Box(Modifier.weight(1f).fillMaxHeight()) {
                        if (page != null) key(page) { DevicePage(app, page.id, null) } else Blank(Icons.Outlined.DesktopMac, "选择一台电脑")
                    }
                }
            } else if (page != null) {
                BackHandler { app.select(null) }
                key(page) { DevicePage(app, page.id) { app.select(null) } }
            } else {
                DeviceList(app, onTailnet, null) { adding = true }
            }
        }
        if (adding) AddDeviceScreen(app) { adding = false }
        val alert by app.alert.collectAsState()
        alert?.let { NoticeDialog(it) { app.alert.value = null } }
    }
}

/** Discovered computers that are not in the list yet. */
private fun newcomers(known: List<SavedDevice>, found: List<DiscoveredDevice>): List<DiscoveredDevice> {
    val prints = known.mapNotNull { it.print }.toSet()
    val addresses = known.flatMap { it.addresses }.toSet()
    return found.filter { it.fingerprint !in prints && it.addresses.none(addresses::contains) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DeviceList(app: AppModel, onTailnet: Boolean, selected: String?, add: () -> Unit) {
    val devices by app.store.devices.collectAsStateWithLifecycle()
    val reachability by app.store.reachability.collectAsStateWithLifecycle()
    val nearby by app.discovery.nearby.collectAsStateWithLifecycle()
    val tailnet by app.discovery.tailnet.collectAsStateWithLifecycle()
    val found = newcomers(devices, nearby + tailnet)
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }
    val insets = WindowInsets.safeDrawing.asPaddingValues()
    val direction = LocalLayoutDirection.current
    val needsTailscale = !onTailnet && devices.any { d -> d.addresses.any { it.startsWith("100.") } && reachability[d.id] == Reachability.Offline }

    Column {
        PageBar("KadaRemote", null) { IconButton(add) { Icon(Icons.Outlined.Add, "添加电脑") } }
        PullToRefreshBox(refreshing, { scope.launch { refreshing = true; app.store.refresh(); refreshing = false } }) {
            LazyColumn(
                Modifier.fillMaxSize(),
                contentPadding = PaddingValues(16.dp + insets.calculateStartPadding(direction), 4.dp, 16.dp + insets.calculateEndPadding(direction), 24.dp + insets.calculateBottomPadding()),
                verticalArrangement = Arrangement.spacedBy(20.dp),
            ) {
                if (needsTailscale) item { TailscaleHint() }
                if (devices.isEmpty()) item { EmptyState(add) } else item {
                    Group("我的设备") {
                        devices.forEach { d ->
                            DeviceRow(app, d, reachability[d.id] ?: Reachability.Checking, d.id == selected)
                        }
                    }
                }
                if (found.isNotEmpty()) item {
                    Group("发现的电脑") { found.forEach { FoundRow(it) { app.add(it) } } }
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun DeviceRow(app: AppModel, device: SavedDevice, state: Reachability, selected: Boolean) {
    var menu by remember { mutableStateOf(false) }
    val offline = state == Reachability.Offline
    val file = app.store.thumbnail(device.id)
    val picture = rememberPicture(file, app.selected.collectAsState().value to file.lastModified())
    Box {
        Row(
            Modifier.fillMaxWidth().background(if (selected) MaterialTheme.colorScheme.primary.copy(alpha = 0.12f) else MaterialTheme.colorScheme.surfaceContainer)
                .combinedClickable(onLongClick = { menu = true }, onLongClickLabel = "更多") { app.select(device.id) }.padding(14.dp, 11.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(13.dp),
        ) {
            Box(Modifier.size(80.dp, 50.dp).clip(RoundedCornerShape(9.dp)).background(MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)).alpha(if (offline) 0.6f else 1f), Alignment.Center) {
                if (picture != null) Image(
                    picture, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop,
                    colorFilter = if (offline) ColorFilter.colorMatrix(ColorMatrix().apply { setToSaturation(0f) }) else null,
                ) else Icon(device.icon, null, tint = MaterialTheme.colorScheme.primary)
            }
            Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(device.title, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Dot(if (state.isOnline) Signal.good else MaterialTheme.colorScheme.outline)
                    Text(listOf(state.label, device.os).filter(String::isNotEmpty).joinToString("  "), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                }
            }
        }
        DropdownMenu(menu, { menu = false }) {
            DropdownMenuItem({ Text("删除") }, { menu = false; app.remove(device.id) }, leadingIcon = { Icon(Icons.Outlined.Delete, null) })
        }
    }
}

@Composable
private fun FoundRow(found: DiscoveredDevice, add: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(onClick = add).padding(16.dp, 12.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
        Icon(if ("book" in found.model.lowercase()) Icons.Outlined.LaptopMac else Icons.Outlined.DesktopMac, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.weight(1f)) {
            Text(found.name, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(if (found.viaTailnet) "在你的 Tailscale 网络里" else "在同一个局域网里", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Text("添加", color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelLarge)
    }
}

@Composable
private fun EmptyState(add: () -> Unit) = Group {
    Column(Modifier.fillMaxWidth().padding(24.dp, 36.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Icon(Icons.Outlined.Devices, null, Modifier.size(52.dp), tint = MaterialTheme.colorScheme.primary)
        Text("添加你的第一台电脑", style = MaterialTheme.typography.titleMedium)
        Text("在 Mac 上打开 KadaRemote，扫描“本机”页里的二维码就能连上。", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        Button(add) {
            Icon(Icons.Outlined.QrCodeScanner, null, Modifier.size(20.dp))
            Gap(8)
            Text("添加电脑")
        }
    }
}

@Composable
private fun TailscaleHint() = Group {
    val context = LocalContext.current
    Row(Modifier.fillMaxWidth().padding(16.dp, 12.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(Icons.Outlined.WifiOff, null, tint = Signal.warn)
        Column(Modifier.weight(1f)) {
            Text("这台设备没有连上 Tailscale", style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Text("不在同一个局域网时，需要它才能连到电脑。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        val open: Intent? = remember { context.packageManager.getLaunchIntentForPackage("com.tailscale.ipn") }
        if (open != null) OutlinedButton({ context.startActivity(open) }) { Text("打开") }
    }
}
