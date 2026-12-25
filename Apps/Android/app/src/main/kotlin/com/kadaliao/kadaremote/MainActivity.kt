package com.kadaliao.kadaremote

import android.app.PictureInPictureParams
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.util.Rational
import android.view.OrientationEventListener
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.KeyOff
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.kadaliao.kadaremote.core.Size
import com.kadaliao.kadaremote.desktop.DesktopScreen
import com.kadaliao.kadaremote.terminal.TerminalScreen
import com.kadaliao.kadaremote.ui.Blank
import com.kadaliao.kadaremote.ui.HomeScreen
import com.kadaliao.kadaremote.ui.KadaTheme

class MainActivity : ComponentActivity() {
    /** The desktop's own view goes here, below everything that is drawn with Compose. */
    lateinit var stage: FrameLayout
        private set

    private val app get() = (application as KadaApp).model

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        stage = FrameLayout(this)
        val controls = ComposeView(this)
        controls.setContent { app.fold({ Root(it) }) { Broken(it) } }
        setContentView(FrameLayout(this).apply {
            addView(stage, MATCH_PARENT, MATCH_PARENT)
            addView(controls, MATCH_PARENT, MATCH_PARENT)
        })
        if (savedInstanceState == null) handle(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }

    private fun handle(intent: Intent?) { if (intent?.action == Intent.ACTION_VIEW) intent.dataString?.let { link -> app.onSuccess { it.open(link) } } }

    override fun onStart() {
        super.onStart()
        app.onSuccess { it.resume() }
    }

    override fun onStop() {
        super.onStop()
        app.onSuccess { it.pause() }
    }

    // MARK: The screen while a desktop is shown

    @Suppress("DEPRECATION")
    private val wifi by lazy {
        val mode = WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        (applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager).createWifiLock(mode, "KadaRemote:desktop").apply { setReferenceCounted(false) }
    }

    /** The whole screen without bars, awake, and Wi-Fi that does not doze. */
    fun immersive(on: Boolean) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = when {
                !on -> WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_DEFAULT
                Build.VERSION.SDK_INT >= 30 -> WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                else -> WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (on) {
            bars.hide(WindowInsetsCompat.Type.systemBars())
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            wifi.acquire()
        } else {
            bars.show(WindowInsetsCompat.Type.systemBars())
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            wifi.release()
            turning.disable()
            requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        }
    }

    // MARK: Turning

    private var wantsLandscape = false

    /** Lets go of the direction once the phone is held that way, so that turning it works as usual again. */
    private val turning by lazy {
        object : OrientationEventListener(this) {
            override fun onOrientationChanged(degrees: Int) {
                if (degrees == ORIENTATION_UNKNOWN) return
                val fromUpright = (degrees % 180).let { minOf(it, 180 - it) }
                if (if (wantsLandscape) fromUpright < 60 else fromUpright > 30) return
                // With rotation switched off the system would turn right back.
                if (Settings.System.getInt(contentResolver, Settings.System.ACCELEROMETER_ROTATION, 0) == 0) return
                requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                disable()
            }
        }
    }

    val isPortrait get() = resources.configuration.orientation == Configuration.ORIENTATION_PORTRAIT

    /** Turns the picture without the phone being turned. */
    fun turn(landscape: Boolean) {
        wantsLandscape = landscape
        requestedOrientation = if (landscape) ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE else ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
        if (turning.canDetectOrientation()) turning.enable()
    }

    // MARK: Small window

    val hasSmallWindow get() = packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    fun shrink(video: Size) {
        val model = app.getOrNull()?.desktop?.value ?: return
        // Android takes no shapes longer than this.
        val shape = if (video.isEmpty) 1.6 else (video.width / video.height).coerceIn(0.42, 2.38)
        model.smallWindow(true)
        val entered = try {
            enterPictureInPictureMode(PictureInPictureParams.Builder().setAspectRatio(Rational((shape * 1000).toInt(), 1000)).build())
        } catch (_: IllegalStateException) { false }
        if (!entered) {
            model.smallWindow(false)
            model.say("系统没有允许 KadaRemote 使用小窗")
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        app.getOrNull()?.desktop?.value?.smallWindow(isInPictureInPictureMode)
    }
}

@Composable
private fun Root(app: AppModel) {
    val desktop by app.desktop.collectAsState()
    val terminal by app.terminal.collectAsState()
    val pages = rememberSaveableStateHolder()
    val open = desktop
    val bridge = terminal
    when {
        open != null -> KadaTheme(dark = true) { CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onSurface) { DesktopScreen(app, open) } }
        bridge != null -> KadaTheme(dark = true) { CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onSurface) { TerminalScreen(app, bridge) } }
        else -> KadaTheme { CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onBackground) { pages.SaveableStateProvider("home") { HomeScreen(app) } } }
    }
}

@Composable
private fun Broken(error: Throwable) = KadaTheme {
    CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onBackground) {
        Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) { Blank(Icons.Outlined.KeyOff, "无法读取本机密钥", error.localizedMessage) }
    }
}
