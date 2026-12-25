package com.kadaliao.kadaremote.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.text.format.DateUtils
import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.NoteAdd
import androidx.compose.material.icons.filled.ArrowCircleDown
import androidx.compose.material.icons.filled.ArrowCircleUp
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.DriveFolderUpload
import androidx.compose.material.icons.outlined.FolderOpen
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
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
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.PhoneFiles
import com.kadaliao.kadaremote.core.DirectoryListing
import com.kadaliao.kadaremote.core.FileTransfers
import com.kadaliao.kadaremote.core.RemoteSort
import com.kadaliao.kadaremote.core.Transfer
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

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

@Composable
private fun TransferRow(t: Transfer, files: FileTransfers) {
    val context = LocalContext.current
    val failed = t.state as? Transfer.State.Failed
    fun size(n: Long) = Formatter.formatFileSize(context, n)
    val detail = when (t.state) {
        Transfer.State.Waiting -> "等待中"
        Transfer.State.Running -> "${size(t.moved)} / ${size(t.size)}"
        Transfer.State.Done -> if (t.isUpload) "已放到电脑的“下载”文件夹，${size(t.size)}" else "已下载，${size(t.size)}"
        is Transfer.State.Failed -> t.state.let { (it as Transfer.State.Failed).why }
    }
    Column(Modifier.padding(16.dp, 10.dp, 8.dp, 10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(if (t.isUpload) Icons.Filled.ArrowCircleUp else Icons.Filled.ArrowCircleDown, null, tint = if (t.isUpload) MaterialTheme.colorScheme.primary else Signal.good)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(t.name, maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.bodyMedium)
                if (t.state == Transfer.State.Running) LinearProgressIndicator({ t.fraction }, Modifier.fillMaxWidth())
                Text(detail, style = MaterialTheme.typography.bodySmall, color = if (failed != null) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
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

@Composable
private fun RemoteBrowser(app: AppModel, files: FileTransfers, home: String, close: () -> Unit) {
    val context = LocalContext.current
    val listing by files.listing.collectAsState()
    val loading by files.loading.collectAsState()
    val error by files.error.collectAsState()
    var path by rememberSaveable { mutableStateOf("$home/Downloads") }
    var search by rememberSaveable { mutableStateOf("") }
    var started by remember { mutableStateOf<String?>(null) }

    fun go(to: String) {
        path = to
        search = ""
    }
    LaunchedEffect(path) {
        files.list(path)
        files.transfers.collect { all -> started = all.firstOrNull { !it.isUpload && it.state != Transfer.State.Done }?.name }
    }
    BackHandler(onBack = close)

    // Nothing while another folder is still on screen.
    val shown = listing?.takeIf { it.path == path }
    val entries = app.settings.fileSort.sorted(shown?.entries.orEmpty().filter { search.isBlank() || it.name.contains(search.trim(), ignoreCase = true) })
    Column(Modifier.fillMaxSize().solid().background(MaterialTheme.colorScheme.background), horizontalAlignment = Alignment.CenterHorizontally) {
        PageBar(path.substringAfterLast('/').ifEmpty { "/" }, close) { Places(app, home, ::go) }
        LazyColumn(Modifier.widthIn(max = 720.dp).fillMaxSize(), contentPadding = edges()) {
            item {
                OutlinedTextField(search, { search = it }, Modifier.fillMaxWidth().padding(bottom = 10.dp), singleLine = true, shape = RoundedCornerShape(16.dp),
                    leadingIcon = { Icon(Icons.Outlined.Search, null) }, placeholder = { Text("在这个文件夹里找") })
            }
            started?.let { name -> item { Text("正在下载“$name”，进度在上一页。", Modifier.padding(6.dp, 4.dp), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary) } }
            (error ?: shown?.error)?.let { why ->
                item {
                    Row(Modifier.padding(6.dp, 10.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Icon(Icons.Outlined.WarningAmber, null, tint = Signal.warn)
                        Text(why)
                    }
                }
            }
            if (path != "/" && path.contains('/')) item { FileRow({ go(path.substringBeforeLast('/').ifEmpty { "/" }) }, { Icon(Icons.Outlined.DriveFolderUpload, null, tint = MaterialTheme.colorScheme.onSurfaceVariant) }, "上一级", null) }
            items(entries, { it.name }) { e -> EntryRow(context, e) { if (e.isDirectory) go(path.trimEnd('/') + "/" + e.name) else files.download(path.trimEnd('/') + "/" + e.name, e.size) } }
            if (loading) item { Box(Modifier.fillMaxWidth().padding(24.dp), Alignment.Center) { CircularProgressIndicator() } }
            else if (shown != null && shown.error == null && entries.isEmpty()) item { Text(if (search.isBlank()) "这个文件夹是空的" else "没有找到", Modifier.padding(6.dp, 16.dp), color = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
    }
}

@Composable
private fun EntryRow(context: Context, e: DirectoryListing.Entry, open: () -> Unit) {
    val detail = if (e.isDirectory) null else Formatter.formatFileSize(context, e.size) + "  " +
        DateUtils.formatDateTime(context, e.modified, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_SHOW_YEAR or DateUtils.FORMAT_ABBREV_ALL)
    FileRow(open, { if (e.isDirectory) Icon(Icons.Filled.Folder, null, tint = MaterialTheme.colorScheme.primary) else Icon(Icons.Outlined.Description, null, tint = MaterialTheme.colorScheme.onSurfaceVariant) }, e.name, detail) {
        if (e.isDirectory) Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null, tint = MaterialTheme.colorScheme.outline) else Icon(Icons.Outlined.Download, "下载", tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun FileRow(open: () -> Unit, icon: @Composable () -> Unit, title: String, detail: String?, end: @Composable () -> Unit = {}) {
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClick = open).padding(6.dp, 12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        icon()
        Column(Modifier.weight(1f)) {
            Text(title, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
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
