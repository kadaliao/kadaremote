package com.kadaliao.kadaremote.ui

import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.DesktopMac
import androidx.compose.material.icons.outlined.LaptopMac
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.kadaliao.kadaremote.core.PairingCode
import com.kadaliao.kadaremote.core.Route
import com.kadaliao.kadaremote.core.SavedDevice
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

val SavedDevice.icon: ImageVector get() = if (isLaptop) Icons.Outlined.LaptopMac else Icons.Outlined.DesktopMac

/** The picture in a file, read away from the main thread, and again when [version] changes. */
@Composable
fun rememberPicture(file: File, version: Any? = null): ImageBitmap? =
    produceState<ImageBitmap?>(null, file, version) { value = withContext(Dispatchers.IO) { BitmapFactory.decodeFile(file.path)?.asImageBitmap() } }.value

@Composable
fun rememberPicture(data: ByteArray): ImageBitmap? =
    produceState<ImageBitmap?>(null, data) { value = withContext(Dispatchers.Default) { BitmapFactory.decodeByteArray(data, 0, data.size)?.asImageBitmap() } }.value

@Composable
fun Dot(color: Color) = Box(Modifier.size(7.dp).background(color, CircleShape))

/** Whether the connection is direct or goes through a relay. */
@Composable
fun RouteBadge(route: Route, modifier: Modifier = Modifier) {
    val color = if (route.kind == Route.Kind.relay) Signal.warn else Signal.good
    Row(modifier.clearAndSetSemantics { contentDescription = route.detail }, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
        Dot(color)
        Text(route.title, color = color, style = MaterialTheme.typography.labelMedium)
    }
}

/** Icon over caption, the building block of the action rows. */
@Composable
fun ActionTile(title: String, icon: ImageVector, modifier: Modifier = Modifier, active: Boolean = false, enabled: Boolean = true, action: () -> Unit) {
    Column(
        modifier.clip(RoundedCornerShape(14.dp)).clickable(enabled, role = Role.Button, onClick = action).height(62.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(5.dp, Alignment.CenterVertically),
    ) {
        val color = if (active) MaterialTheme.colorScheme.primary else LocalContentColor.current
        Icon(icon, null, Modifier.size(23.dp), tint = color)
        Text(title, color = color, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
fun <T> Segments(options: List<T>, selected: T, title: (T) -> String, modifier: Modifier = Modifier, pick: (T) -> Unit) {
    SingleChoiceSegmentedButtonRow(modifier.fillMaxWidth()) {
        options.forEachIndexed { i, option ->
            SegmentedButton(option == selected, { pick(option) }, SegmentedButtonDefaults.itemShape(i, options.size), icon = {}) {
                Text(title(option), maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 13.sp)
            }
        }
    }
}

@Composable
fun SwitchRow(title: String, on: Boolean, detail: String? = null, enabled: Boolean = true, change: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).clickable(enabled, role = Role.Switch) { change(!on) },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyMedium)
            if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Switch(on, null, enabled = enabled)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PageBar(title: String, back: (() -> Unit)?, closes: Boolean = false, subtitle: String? = null, actions: @Composable RowScope.() -> Unit = {}) = TopAppBar(
    title = {
        Column {
            Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis, style = if (subtitle != null) MaterialTheme.typography.titleMedium else MaterialTheme.typography.titleLarge)
            if (subtitle != null) Text(subtitle, maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    },
    navigationIcon = {
        if (back != null) IconButton(back) { if (closes) Icon(Icons.Outlined.Close, "关闭") else Icon(Icons.AutoMirrored.Outlined.ArrowBack, "返回") }
    },
    actions = actions,
    colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Transparent, scrolledContainerColor = Color.Transparent),
)

/** A titled group of rows on a card. */
@Composable
fun Group(title: String? = null, footer: String? = null, modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Column(modifier.fillMaxWidth()) {
        if (title != null) Text(title, Modifier.padding(start = 6.dp, bottom = 8.dp), style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(MaterialTheme.colorScheme.surfaceContainer)) { content() }
        if (footer != null) Text(footer, Modifier.padding(start = 6.dp, top = 8.dp, end = 6.dp), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
fun InfoRow(label: String, value: String) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp), horizontalArrangement = Arrangement.spacedBy(16.dp)) {
        Text(label, style = MaterialTheme.typography.bodyMedium)
        SelectionContainer(Modifier.weight(1f)) {
            Text(value, Modifier.fillMaxWidth(), textAlign = TextAlign.End, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

/** Something that stands in the middle of an empty page. */
@Composable
fun Blank(icon: ImageVector, title: String, detail: String? = null) {
    Column(Modifier.fillMaxSize().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
        Icon(icon, null, Modifier.size(44.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(title, style = MaterialTheme.typography.titleMedium)
        if (detail != null) Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
    }
}

/** Asks for the eight-character pairing code. */
@Composable
fun PairingCodeDialog(name: String, attemptsLeft: Int?, submit: (String) -> Unit, cancel: () -> Unit) {
    var code by remember(attemptsLeft) { mutableStateOf(TextFieldValue()) }
    val focus = remember { FocusRequester() }
    AlertDialog(
        onDismissRequest = {},
        title = { Text("输入配对码") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text("在“$name”上打开 KadaRemote，“本机”页里有 8 位配对码。只需要输入这一次。")
                OutlinedTextField(
                    code, {
                        val clean = PairingCode.normalize(it.text).take(PairingCode.LENGTH)
                        val shown = if (clean.length > 4) "${clean.take(4)} ${clean.drop(4)}" else clean
                        code = TextFieldValue(shown, TextRange(shown.length))
                        if (clean.length == PairingCode.LENGTH) submit(clean)
                    },
                    Modifier.fillMaxWidth().focusRequester(focus), singleLine = true, isError = attemptsLeft != null,
                    placeholder = { Text("K7PM 2QXR", Modifier.fillMaxWidth(), textAlign = TextAlign.Center, fontSize = 26.sp, fontFamily = FontFamily.Monospace) },
                    textStyle = TextStyle(fontSize = 26.sp, fontWeight = FontWeight.Medium, fontFamily = FontFamily.Monospace, textAlign = TextAlign.Center, color = LocalContentColor.current),
                    keyboardOptions = KeyboardOptions(KeyboardCapitalization.Characters, autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii),
                )
                if (attemptsLeft != null) Text(
                    if (attemptsLeft > 0) "配对码不对，还可以试 $attemptsLeft 次" else "配对码不对。电脑上的配对码已经更换，请一分钟后用新的再试。",
                    color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(cancel) { Text("取消") } },
    )
    LaunchedEffect(Unit) { focus.requestFocus() }
}

@Composable
fun NoticeDialog(text: String, close: () -> Unit) =
    AlertDialog(close, { TextButton(close) { Text("好") } }, title = { Text("提示") }, text = { Text(text) })

/** A name to be typed; empty goes back to [usual]. */
@Composable
fun NameDialog(title: String, usual: String, now: String, done: (String?) -> Unit) {
    var text by remember { mutableStateOf(TextFieldValue(now, TextRange(now.length))) }
    val focus = remember { FocusRequester() }
    AlertDialog(
        { done(null) }, { TextButton({ done(text.text.trim()) }) { Text("好") } }, title = { Text(title) },
        text = {
            OutlinedTextField(text, { text = it }, Modifier.fillMaxWidth().focusRequester(focus), singleLine = true, placeholder = { Text(usual) },
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions { done(text.text.trim()) })
        },
        dismissButton = { TextButton({ done(null) }) { Text("取消") } },
    )
    LaunchedEffect(Unit) { focus.requestFocus() }
}

/** A picture that fills its frame, whatever its shape. */
@Composable
fun Fill(image: ImageBitmap, modifier: Modifier = Modifier) = Image(image, null, modifier.fillMaxSize(), contentScale = ContentScale.Crop)

@Composable
fun Gap(width: Int) = Spacer(Modifier.width(width.dp))

/** A page that lies over this one hides it from screen readers as well. */
fun Modifier.covered(on: Boolean) = if (on) clearAndSetSemantics {} else this

/** Lets no touch through to what lies below. */
fun Modifier.solid() = pointerInput(Unit) { awaitPointerEventScope { while (true) awaitPointerEvent() } }
