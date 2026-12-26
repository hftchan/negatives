package local.lrhost.negatives.ui

import android.os.Build
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext

val FilmAmber = Color(0xFFFF9E45)
val FilmCard = Color(0xFF1C1C1E)
val FilmSurface = Color(0xFF121214)

private val FilmDarkColors = darkColorScheme(
    primary = FilmAmber,
    onPrimary = Color.Black,
    primaryContainer = Color(0xFF3E2610),
    onPrimaryContainer = FilmAmber,
    secondary = Color(0xFFD8B898),
    onSecondary = Color.Black,
    background = Color.Black,
    onBackground = Color(0xFFF5F5F7),
    surface = FilmSurface,
    onSurface = Color(0xFFF5F5F7),
    surfaceVariant = FilmCard,
    onSurfaceVariant = Color(0xFFAEAEB2),
    outline = Color(0xFF3A3A3C)
)

@Composable
fun NegativesTheme(dynamicColor: Boolean = false, content: @Composable () -> Unit) {
    val ctx = LocalContext.current
    val scheme = if (dynamicColor && Build.VERSION.SDK_INT >= 31) {
        dynamicDarkColorScheme(ctx).copy(background = Color.Black, surface = FilmSurface)
    } else FilmDarkColors
    MaterialTheme(colorScheme = scheme, content = content)
}

fun formatBytes(bytes: Long): String {
    if (bytes < 1024L) return "$bytes B"
    val kb = bytes / 1024.0
    if (kb < 1024.0) return "%.0f KB".format(kb)
    val mb = kb / 1024.0
    if (mb < 1024.0) return "%.1f MB".format(mb)
    return "%.2f GB".format(mb / 1024.0)
}
