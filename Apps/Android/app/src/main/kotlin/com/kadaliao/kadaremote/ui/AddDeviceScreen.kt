package com.kadaliao.kadaremote.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import android.util.Size
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.kadaliao.kadaremote.AppModel
import com.kadaliao.kadaremote.core.Wire
import java.util.concurrent.Executors

@Composable
fun AddDeviceScreen(app: AppModel, close: () -> Unit) {
    val context = LocalContext.current
    var address by rememberSaveable { mutableStateOf("") }
    fun allowed() = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
    var camera by remember { mutableStateOf(allowed()) }
    var refused by rememberSaveable { mutableStateOf(false) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { camera = it; refused = !it }
    // It may have been allowed in the settings.
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { camera = allowed() }
    fun add() { if (app.add(address.trim())) close() }

    BackHandler(onBack = close)
    Column(Modifier.fillMaxSize().solid().background(MaterialTheme.colorScheme.background), horizontalAlignment = Alignment.CenterHorizontally) {
        PageBar("添加电脑", close, closes = true)
        Column(Modifier.widthIn(max = 640.dp).verticalScroll(rememberScrollState()).imePadding().navigationBarsPadding().padding(16.dp, 4.dp, 16.dp, 24.dp), verticalArrangement = Arrangement.spacedBy(24.dp)) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(Modifier.fillMaxWidth().height(280.dp).clip(RoundedCornerShape(20.dp)).background(Color.Black), Alignment.Center) {
                    when {
                        camera -> Scanner { app.open(it).also { ok -> if (ok) close() } }
                        refused -> Column(Modifier.padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                            Text("没有相机权限。可以在系统设置里打开，或者在下面手动输入地址。", color = Color.White.copy(alpha = 0.8f), textAlign = TextAlign.Center)
                            TextButton({ context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))) }) { Text("打开设置") }
                        }
                        else -> Button({ ask.launch(Manifest.permission.CAMERA) }) {
                            Icon(Icons.Outlined.QrCodeScanner, null, Modifier.size(20.dp))
                            Gap(8)
                            Text("扫描二维码")
                        }
                    }
                }
                Text("在 Mac 上打开 KadaRemote，扫描“本机”页里的二维码。", Modifier.padding(horizontal = 6.dp), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Group("手动输入", "可以填 Tailscale 的 IP 或设备名，也可以填局域网 IP。端口不是 ${Wire.DEFAULT_PORT} 时写成 地址:端口。") {
                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    OutlinedTextField(
                        address, { address = it }, Modifier.fillMaxWidth(), singleLine = true, label = { Text("地址或名称") },
                        placeholder = { Text("例如 100.64.0.2 或 mac-mini") },
                        keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, KeyboardType.Uri, ImeAction.Done),
                        keyboardActions = KeyboardActions { add() },
                    )
                    Button(::add, Modifier.fillMaxWidth(), enabled = AppModel.canAdd(address)) { Text("添加") }
                }
            }
        }
    }
}

/** Camera preview that reports QR codes until one is accepted. */
@Composable
private fun Scanner(found: (String) -> Boolean) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val view = remember { PreviewView(context).apply { implementationMode = PreviewView.ImplementationMode.COMPATIBLE } }
    AndroidView({ view }, Modifier.fillMaxSize())
    DisposableEffect(owner) {
        val worker = Executors.newSingleThreadExecutor()
        val main = ContextCompat.getMainExecutor(context)
        var done = false
        var provider: ProcessCameraProvider? = null
        val preview = Preview.Builder().build().apply { surfaceProvider = view.surfaceProvider }
        val analysis = ImageAnalysis.Builder()
            .setResolutionSelector(ResolutionSelector.Builder().setResolutionStrategy(ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)).build())
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
        val reader = MultiFormatReader().apply { setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE), DecodeHintType.TRY_HARDER to true)) }
        analysis.setAnalyzer(worker) { image -> image.use { read(reader, it) }?.let { text -> main.execute { if (!done) done = found(text) } } }
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            if (done) return@addListener
            try {
                provider = future.get().apply {
                    unbindAll()
                    bindToLifecycle(owner, if (hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA, preview, analysis)
                }
            } catch (_: Exception) {}  // No camera, or another app holds it; the address can still be typed.
        }, main)
        onDispose {
            done = true
            provider?.unbind(preview, analysis)
            worker.shutdown()
        }
    }
}

private fun read(reader: MultiFormatReader, image: ImageProxy): String? {
    // Brightness is all it takes, and comes first in this format.
    val plane = image.planes[0]
    val data = ByteArray(plane.buffer.remaining()).also { plane.buffer.get(it) }
    // The last row may end before its padding does.
    val rows = minOf(image.height, (data.size + plane.rowStride - image.width) / plane.rowStride)
    val padded = if (data.size < rows * plane.rowStride) data.copyOf(rows * plane.rowStride) else data
    val source = PlanarYUVLuminanceSource(padded, plane.rowStride, rows, 0, 0, image.width, rows, false)
    return try { reader.decodeWithState(BinaryBitmap(HybridBinarizer(source))).text } catch (_: ReaderException) { null } finally { reader.reset() }
}
