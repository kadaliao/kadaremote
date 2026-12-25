package com.kadaliao.kadaremote.ui

import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.Color
import androidx.core.view.WindowCompat

private val light = lightColorScheme(
    primary = Color(0xFF2E6BFF), onPrimary = Color.White, primaryContainer = Color(0xFFDCE6FF), onPrimaryContainer = Color(0xFF0B2A78),
    secondary = Color(0xFF55607A), onSecondary = Color.White, secondaryContainer = Color(0xFFDFE6F7), onSecondaryContainer = Color(0xFF1A2540),
    tertiary = Color(0xFF2E6BFF), onTertiary = Color.White,
    background = Color(0xFFF2F3F7), onBackground = Color(0xFF15171C), surface = Color(0xFFF2F3F7), onSurface = Color(0xFF15171C),
    surfaceVariant = Color(0xFFE4E6EC), onSurfaceVariant = Color(0xFF666B77),
    surfaceContainerLowest = Color.White, surfaceContainerLow = Color.White, surfaceContainer = Color.White,
    surfaceContainerHigh = Color(0xFFF7F8FB), surfaceContainerHighest = Color(0xFFE9EBF1),
    outline = Color(0xFF9A9FAC), outlineVariant = Color(0xFFDDDFE6), error = Color(0xFFD93A32), onError = Color.White,
)

private val dark = darkColorScheme(
    primary = Color(0xFF5C8FFF), onPrimary = Color.White, primaryContainer = Color(0xFF223B7A), onPrimaryContainer = Color(0xFFDCE6FF),
    secondary = Color(0xFFB4BED6), onSecondary = Color(0xFF1E2840), secondaryContainer = Color(0xFF303A54), onSecondaryContainer = Color(0xFFDFE6F7),
    tertiary = Color(0xFF5C8FFF), onTertiary = Color.White,
    background = Color(0xFF101114), onBackground = Color(0xFFEDEEF2), surface = Color(0xFF101114), onSurface = Color(0xFFEDEEF2),
    surfaceVariant = Color(0xFF2C2E35), onSurfaceVariant = Color(0xFFA2A7B4),
    surfaceContainerLowest = Color(0xFF0B0C0E), surfaceContainerLow = Color(0xFF1B1C21), surfaceContainer = Color(0xFF1B1C21),
    surfaceContainerHigh = Color(0xFF24262C), surfaceContainerHighest = Color(0xFF32343C),
    outline = Color(0xFF767B88), outlineVariant = Color(0xFF33353D), error = Color(0xFFFF6B60), onError = Color.Black,
)

/** Colours with a meaning that the scheme has no place for. */
object Signal {
    val good = Color(0xFF34C759)
    val fair = Color(0xFFFFCC00)
    val warn = Color(0xFFFF9500)
    val bad = Color(0xFFFF453A)
}

@Composable
fun KadaTheme(dark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    val activity = LocalActivity.current
    SideEffect {
        val window = activity?.window ?: return@SideEffect
        WindowCompat.getInsetsController(window, window.decorView).apply { isAppearanceLightStatusBars = !dark; isAppearanceLightNavigationBars = !dark }
    }
    MaterialTheme(colorScheme = if (dark) com.kadaliao.kadaremote.ui.dark else light, content = content)
}
