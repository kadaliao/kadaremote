package com.kadaliao.kadaremote.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.text.format.DateUtils
import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.NoteAdd
import androidx.compose.material.icons.filled.ArrowCircleDown
import androidx.compose.material.icons.filled.ArrowCircleUp
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.DriveFolderUpload
import androidx.compose.material.icons.outlined.FolderOpen
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.MusicNote
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.PhoneFiles
import com.kadaliao.kadaremote.core.DirectoryListing
import com.kadaliao.kadaremote.core.FileTransfers
import com.kadaliao.kadaremote.core.Overall
import com.kadaliao.kadaremote.core.RemoteSort
import com.kadaliao.kadaremote.core.Transfer
import com.kadaliao.kadaremote.core.downloadOf
import com.kadaliao.kadaremote.core.overall
import kotlin.math.ceil
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Names the way to the files, and how far they are while some are on their way. */
val Overall?.title: String get() = if (this == null) "文件传输" else "传输中 ${(fraction * 100).toInt()}%"

@Composable
private fun edges(top: Int = 4): PaddingValues {
    val insets = WindowInsets.safeDrawing.asPaddingValues()
    val direction = LocalLayoutDirection.current
    return PaddingValues(16.dp + insets.calculateStartPadding(direction), top.dp, 16.dp + insets.calculateEndPadding(direction), 24.dp + insets.calculateBottomPadding())
}

@Composable
fun FilesScreen(app: AppModel, open: AppModel.Session, close: () -> Unit) {
    val context = LocalContext.current
    val files = open.files
    val transfers by files.transfers.collectAsState()
    var browsing by rememberSaveable { mutableStateOf(false) }

    // Goes on when this page is closed meanwhile: a video may take a while to come out of the cloud.
    fun send(picked: List<Uri>) = picked.forEach { uri ->
        app.scope.launch {
            val file = withContext(Dispatchers.IO) { PhoneFiles.look(context.applicationContext, uri) }
            if (file != null) files.upload(file.source.toString(), file.name, file.size) else app.alert.value = "有一个文件打不开，没有发送。"
        }
    }
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(), ::send)
    val documents = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments(), ::send)

    BackHandler(onBack = close)
    Box(Modifier.fillMaxSize().solid().background(MaterialTheme.colorScheme.background)) {
        Column(Modifier.covered(browsing), horizontalAlignment = Alignment.CenterHorizontally) {
            PageBar("文件传输", close, closes = true)
            LazyColumn(Modifier.widthIn(max = 720.dp).fillMaxSize(), contentPadding = edges(), verticalArrangement = Arrangement.spacedBy(24.dp)) {
                item {
                    Group {
                        Row(Modifier.padding(4.dp, 8.dp)) {
                            val part = Modifier.weight(1f)
                            ActionTile("发送照片和视频", Icons.Outlined.PhotoLibrary, part) { photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)) }
                            ActionTile("发送文件", Icons.AutoMirrored.Outlined.NoteAdd, part) { documents.launch(arrayOf("*/*")) }
                            ActionTile("从电脑下载", Icons.Outlined.Download, part) { browsing = true }
                        }
                    }
                }
                item {
                    Group(footer = "发送的文件在电脑的“下载”文件夹里。下载的文件在手机“下载”里的 KadaRemote 文件夹。") {
                        Row(Modifier.padding(start = 16.dp, end = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text("传输", Modifier.weight(1f).padding(vertical = 14.dp), style = MaterialTheme.typography.titleSmall)
                            if (transfers.any { it.state == Transfer.State.Done }) TextButton(files::clearFinished) { Text("清除已完成") }
                        }
                        if (transfers.isEmpty()) Text("还没有传输记录", Modifier.padding(start = 16.dp, bottom = 18.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
                        transfers.forEach { t ->
                            HorizontalDivider(Modifier.padding(start = 16.dp), color = MaterialTheme.colorScheme.outlineVariant)
                            TransferRow(t, files)
                        }
                    }
                }
            }
        }
        if (browsing) RemoteBrowser(app, files, open.remote.info.collectAsState().value?.home ?: "~") { browsing = false }
    }
}

/** How far a transfer is, in words. */
private fun detail(context: Context, t: Transfer): String {
    fun size(n: Long) = Formatter.formatShortFileSize(context, n)
    return when (val state = t.state) {
        Transfer.State.Waiting -> "等待中"
        // All of it is here, but not yet in its place.
        Transfer.State.Running -> "${size(t.moved)} / ${size(t.size)}，${if (t.moved >= t.size) "马上就好" else pace(context, t.rate, t.remaining)}"
        Transfer.State.Done -> if (t.isUpload) "已放到电脑的“下载”文件夹，${size(t.size)}" else "已下载，${size(t.size)}"
        is Transfer.State.Failed -> state.why
    }
}

/** "2.1 MB/秒，还剩 13 秒" */
private fun pace(context: Context, rate: Double, remaining: Double?): String {
    if (rate < 1 || remaining == null) return "等待数据"
    val s = ceil(remaining.coerceAtMost(360_000.0)).toInt().coerceAtLeast(1)
    val time = if (s < 60) "$s 秒" else if (s < 3600) "${(s + 59) / 60} 分钟" else "${s / 3600} 小时 ${s % 3600 / 60} 分钟"
    return "${Formatter.formatShortFileSize(context, rate.toLong())}/秒，还剩 $time"
}

@Composable
private fun TransferRow(t: Transfer, files: FileTransfers) {
    val context = LocalContext.current
    val failed = t.state as? Transfer.State.Failed
    Column(Modifier.padding(16.dp, 10.dp, 8.dp, 10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(if (t.isUpload) Icons.Filled.ArrowCircleUp else Icons.Filled.ArrowCircleDown, null, tint = if (t.isUpload) MaterialTheme.colorScheme.primary else Signal.good)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(t.name, maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.bodyMedium)
                if (t.state == Transfer.State.Running) LinearProgressIndicator({ t.fraction }, Modifier.fillMaxWidth())
                Text(detail(context, t), style = MaterialTheme.typography.bodySmall, color = if (failed != null) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (failed != null) TextButton({ files.retry(t.id) }) { Text("重试") }
            if (t.state != Transfer.State.Done) IconButton({ files.cancel(t.id) }) { Icon(Icons.Outlined.Close, "取消传输") }
        }
        val local = t.local
        if (t.state == Transfer.State.Done && !t.isUpload && local != null) Row(Modifier.padding(start = 28.dp)) {
            TextButton({ view(context, local.toUri(), t.name) }) { Text("打开") }
            TextButton({ share(context, local.toUri(), t.name) }) { Text("分享") }
        }
    }
}

private fun view(context: Context, file: Uri, name: String) {
    val intent = Intent(Intent.ACTION_VIEW).setDataAndType(file, PhoneFiles.type(name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    // Nothing here shows this kind of file: hand it on instead.
    try { context.startActivity(intent) } catch (_: ActivityNotFoundException) { share(context, file, name) }
}

private fun share(context: Context, file: Uri, name: String) =
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType(PhoneFiles.type(name)).putExtra(Intent.EXTRA_STREAM, file).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), name))

/** A file in the folder that is shown. */
private data class RemoteFile(val path: String, val entry: DirectoryListing.Entry) {
    val icon: ImageVector get() = if (entry.isDirectory) Icons.Filled.Folder else PhoneFiles.type(entry.name).let {
        when {
            it.startsWith("image/") -> Icons.Outlined.Image
            it.startsWith("video/") -> Icons.Outlined.Movie
            it.startsWith("audio/") -> Icons.Outlined.MusicNote
            else -> Icons.Outlined.Description
        }
    }

    fun about(context: Context) = Formatter.formatShortFileSize(context, entry.size) + "  " +
        DateUtils.formatDateTime(context, entry.modified, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_SHOW_YEAR or DateUtils.FORMAT_ABBREV_ALL)
}

@Composable
private fun RemoteBrowser(app: AppModel, files: FileTransfers, home: String, close: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val listing by files.listing.collectAsState()
    val loading by files.loading.collectAsState()
    val error by files.error.collectAsState()
    val transfers by files.transfers.collectAsState()
    var path by rememberSaveable { mutableStateOf("$home/Downloads") }
    var search by rememberSaveable { mutableStateOf("") }
    var chosen by remember { mutableStateOf<RemoteFile?>(null) }

    fun go(to: String) {
        path = to
        search = ""
    }
    fun open(file: RemoteFile) {
        if (file.entry.isDirectory) return go(file.path)
        val t = transfers.downloadOf(file.path, file.entry.size)
        val local = t?.local
        if (t?.state != Transfer.State.Done || local == null) chosen = file
        else scope.launch { if (files.stillHas(t)) view(context, local.toUri(), t.name) else chosen = file }
    }
    LaunchedEffect(path) { files.list(path) }
    BackHandler(onBack = close)

    // Nothing while another folder is still on screen.
    val shown = listing?.takeIf { it.path == path }
    val sort = app.settings.fileSort
    val entries = remember(shown, search, sort) {
        sort.sorted(shown?.entries.orEmpty().filter { search.isBlank() || it.name.contains(search.trim(), ignoreCase = true) }).map { RemoteFile(path.trimEnd('/') + "/" + it.name, it) }
    }
    Column(Modifier.fillMaxSize().solid().background(MaterialTheme.colorScheme.background).covered(chosen != null), horizontalAlignment = Alignment.CenterHorizontally) {
        PageBar(path.substringAfterLast('/').ifEmpty { "/" }, close) { Places(app, home, ::go) }
        LazyColumn(Modifier.widthIn(max = 720.dp).fillMaxWidth().weight(1f), contentPadding = edges()) {
            item {
                OutlinedTextField(search, { search = it }, Modifier.fillMaxWidth().padding(bottom = 10.dp), singleLine = true, shape = RoundedCornerShape(16.dp),
                    leadingIcon = { Icon(Icons.Outlined.Search, null) }, placeholder = { Text("在这个文件夹里找") })
            }
            (error ?: shown?.error)?.let { why ->
                item {
                    Row(Modifier.padding(6.dp, 10.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Icon(Icons.Outlined.WarningAmber, null, tint = Signal.warn)
                        Text(why)
                    }
                }
            }
            if (path != "/" && path.contains('/')) item {
                FileRow({ go(path.substringBeforeLast('/').ifEmpty { "/" }) }, { Box(Modifier.size(40.dp), Alignment.Center) { Icon(Icons.Outlined.DriveFolderUpload, null, tint = MaterialTheme.colorScheme.onSurfaceVariant) } }, "上一级", null)
            }
            items(entries, { it.path }) { file -> EntryRow(files, file, if (file.entry.isDirectory) null else transfers.downloadOf(file.path, file.entry.size)) { open(file) } }
            if (loading) item { Box(Modifier.fillMaxWidth().padding(24.dp), Alignment.Center) { CircularProgressIndicator() } }
            else if (shown != null && shown.error == null && entries.isEmpty()) item { Text(if (search.isBlank()) "这个文件夹是空的" else "没有找到", Modifier.padding(6.dp, 16.dp), color = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
        TransferBar(transfers, close)
    }
    chosen?.let { file -> FilePage(files, file, transfers.downloadOf(file.path, file.entry.size)) { chosen = null } }
}

/** Everything that is on its way, in one line. Leads to the list of transfers. */
@Composable
private fun TransferBar(transfers: List<Transfer>, open: () -> Unit) {
    val context = LocalContext.current
    val all = transfers.overall ?: return
    val one = transfers.first { it.isActive }
    val title = if (all.count > 1) "正在传输 ${all.count} 个文件" else (if (one.isUpload) "正在发送 " else "正在下载 ") + one.name
    Column(
        Modifier.widthIn(max = 720.dp).fillMaxWidth().clip(RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp)).background(MaterialTheme.colorScheme.surfaceContainer)
            .clickable(onClickLabel = "查看所有传输", onClick = open).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom)).padding(20.dp, 14.dp),
        verticalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.titleSmall)
            Text("${(all.fraction * 100).toInt()}%", style = MaterialTheme.typography.titleSmall)
        }
        LinearProgressIndicator({ all.fraction }, Modifier.fillMaxWidth())
        Text(pace(context, all.rate, all.remaining), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/** A picture of what is in a file, once it is here. The second value says whether it is still on its way. */
@Composable
private fun rememberPreview(files: FileTransfers, file: RemoteFile, vararg sides: Int): Pair<ImageBitmap?, Boolean> = produceState<Pair<ImageBitmap?, Boolean>>(null to true, file) {
    value = null to true
    if (!file.entry.isDirectory) {
        // Rows that only fly by while scrolling ask for nothing.
        delay(120)
        for (side in sides) files.preview(file.entry, file.path, side)?.let { data ->
            withContext(Dispatchers.Default) { BitmapFactory.decodeByteArray(data, 0, data.size) }?.let { value = it.asImageBitmap() to true }
        }
    }
    value = value.first to false
}.value

private const val SMALL = 160

@Composable
private fun EntryRow(files: FileTransfers, file: RemoteFile, t: Transfer?, open: () -> Unit) {
    val context = LocalContext.current
    val (picture) = rememberPreview(files, file, SMALL)
    val failed = t?.state is Transfer.State.Failed
    val busy = t != null && (t.isActive || failed)
    FileRow(open, {
        Box(Modifier.size(40.dp).clip(RoundedCornerShape(6.dp)), Alignment.Center) {
            if (picture != null) Fill(picture) else Icon(file.icon, null, tint = if (file.entry.isDirectory) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }, file.entry.name, if (file.entry.isDirectory) null else if (busy) detail(context, t) else file.about(context),
        if (failed) MaterialTheme.colorScheme.error else if (busy) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant) {
        if (file.entry.isDirectory) Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null, tint = MaterialTheme.colorScheme.outline) else DownloadButton(files, file, t)
    }
}

/** Starts a download and shows how far it is. What a tap does changes with it. */
@Composable
private fun DownloadButton(files: FileTransfers, file: RemoteFile, t: Transfer?) = when (t?.state) {
    null -> IconButton({ files.download(file.path, file.entry.size) }) { Icon(Icons.Outlined.Download, "下载 ${file.entry.name}", tint = MaterialTheme.colorScheme.primary) }
    Transfer.State.Done -> Box(Modifier.size(48.dp), Alignment.Center) { Icon(Icons.Filled.CheckCircle, "已下载", tint = Signal.good) }
    is Transfer.State.Failed -> IconButton({ files.retry(t.id) }) { Icon(Icons.Outlined.Refresh, "重新下载", tint = Signal.warn) }
    else -> IconButton({ files.cancel(t.id) }) {
        CircularProgressIndicator({ t.fraction.coerceAtLeast(0.03f) }, Modifier.size(28.dp), strokeWidth = 2.5.dp)
        Icon(Icons.Filled.Stop, "取消下载", Modifier.size(14.dp), tint = MaterialTheme.colorScheme.primary)
    }
}

/** What is in a file on the computer, and everything that can be done with it. */
@Composable
private fun FilePage(files: FileTransfers, file: RemoteFile, t: Transfer?, close: () -> Unit) {
    val context = LocalContext.current
    // The small one may be here already and stands in for the large one.
    val (picture, looking) = rememberPreview(files, file, SMALL, 1400)
    BackHandler(onBack = close)
    Column(Modifier.fillMaxSize().solid().background(MaterialTheme.colorScheme.background), horizontalAlignment = Alignment.CenterHorizontally) {
        PageBar("预览", close)
        Column(
            Modifier.widthIn(max = 560.dp).weight(1f).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)).padding(20.dp, 4.dp, 20.dp, 20.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            Box(Modifier.weight(1f).fillMaxWidth(), Alignment.Center) {
                if (picture != null) Image(picture, "预览", Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                else Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    Icon(file.icon, null, Modifier.size(64.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    if (looking) CircularProgressIndicator() else Text(
                        if (files.canPreview == false) "电脑上的 KadaRemote 更新后，这里能看到文件的内容。" else "这个文件没有预览图，下载后可以打开。",
                        textAlign = TextAlign.Center, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(file.entry.name, textAlign = TextAlign.Center, style = MaterialTheme.typography.titleMedium)
                Text(file.about(context), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            FileActions(files, file, t)
        }
    }
}

@Composable
private fun FileActions(files: FileTransfers, file: RemoteFile, t: Transfer?) {
    val context = LocalContext.current
    when (val state = t?.state) {
        null -> Button({ files.download(file.path, file.entry.size) }, Modifier.fillMaxWidth()) { Text("下载") }
        Transfer.State.Done -> t.local?.let { local ->
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Button({ view(context, local.toUri(), t.name) }, Modifier.weight(1f)) { Text("打开") }
                FilledTonalButton({ share(context, local.toUri(), t.name) }, Modifier.weight(1f)) { Text("分享") }
            }
        }
        is Transfer.State.Failed -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("没有下载完：${state.why}", textAlign = TextAlign.Center, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
            Button({ files.retry(t.id) }, Modifier.fillMaxWidth()) { Text("继续下载") }
        }
        else -> Column {
            LinearProgressIndicator({ t.fraction }, Modifier.fillMaxWidth())
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(detail(context, t), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                TextButton({ files.cancel(t.id) }) { Text("取消") }
            }
        }
    }
}

@Composable
private fun FileRow(open: () -> Unit, icon: @Composable () -> Unit, title: String, detail: String?, color: Color = MaterialTheme.colorScheme.onSurfaceVariant, end: @Composable () -> Unit = {}) {
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClick = open).padding(6.dp, 7.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        icon()
        Column(Modifier.weight(1f)) {
            Text(title, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (detail != null) Text(detail, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall, color = color)
        }
        end()
    }
}

@Composable
private fun Places(app: AppModel, home: String, go: (String) -> Unit) = Box {
    var open by remember { mutableStateOf(false) }
    IconButton({ open = true }) { Icon(Icons.Outlined.FolderOpen, "位置和排序") }
    DropdownMenu(open, { open = false }) {
        for ((name, path) in listOf("个人" to home, "桌面" to "$home/Desktop", "下载" to "$home/Downloads", "文稿" to "$home/Documents")) DropdownMenuItem({ Text(name) }, { open = false; go(path) })
        HorizontalDivider()
        for (sort in RemoteSort.entries) DropdownMenuItem({ Text("按${sort.title}排序") }, { open = false; app.settings.fileSort = sort }, trailingIcon = { RadioButton(app.settings.fileSort == sort, null) })
    }
}
