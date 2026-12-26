package local.lrhost.negatives.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import local.lrhost.negatives.engine.FilmLab
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import kotlin.math.roundToInt

private enum class LabTab(val label: String) { FILM("Film"), TONE("Tone"), COLOR("Color"), SPLIT("Split") }

@Composable
fun FilmLabPanelView(photo: PhotoModel, state: NegativesAppState, modifier: Modifier = Modifier) {
    val scope = rememberCoroutineScope()
    var tab by remember { mutableStateOf(LabTab.FILM) }
    var analyzing by remember { mutableStateOf(false) }
    val recipe = photo.filmLab ?: FilmLab.Recipe()
    val isBW = recipe.filmType == FilmLab.FilmType.BW

    LaunchedEffect(isBW) {
        if (isBW && (tab == LabTab.COLOR || tab == LabTab.SPLIT)) tab = LabTab.TONE
    }

    fun mutate(block: (FilmLab.Recipe) -> FilmLab.Recipe) {
        state.updateFilmLab(photo, block(recipe))
    }

    fun triggerReanalyze() {
        analyzing = true
        scope.launch {
            try { state.reanalyzeFilmLab(photo) } finally { analyzing = false }
        }
    }

    Column(modifier = modifier.background(FilmSurface)) {
        val visibleTabs = LabTab.entries.filter { !(isBW && (it == LabTab.COLOR || it == LabTab.SPLIT)) }
        PrimaryTabRow(selectedTabIndex = visibleTabs.indexOf(tab).coerceAtLeast(0), containerColor = FilmSurface) {
            visibleTabs.forEach { t ->
                Tab(selected = tab == t, onClick = { tab = t }, text = { Text(t.label) })
            }
        }

        Column(
            modifier = Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 14.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            when (tab) {
                LabTab.FILM -> {
                    recipe.analysis?.let { a ->
                        Row(
                            modifier = Modifier.fillMaxWidth()
                                .background(Color.White.copy(alpha = 0.06f), RoundedCornerShape(10.dp))
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Icon(Icons.Default.AutoAwesome, null, tint = FilmAmber, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Built-in Film Lab", style = MaterialTheme.typography.labelMedium, color = FilmAmber)
                            Spacer(Modifier.weight(1f))
                            Text("%.2f D · %.1f stops".format(a.densitySpan, a.estimatedStops), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }

                    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                        FilmLab.FilmType.entries.forEachIndexed { idx, ft ->
                            SegmentedButton(
                                selected = recipe.filmType == ft,
                                onClick = { mutate { it.copy(filmType = ft) } },
                                shape = SegmentedButtonDefaults.itemShape(idx, FilmLab.FilmType.entries.size)
                            ) { Text(ft.label) }
                        }
                    }

                    var profileMenu by remember { mutableStateOf(false) }
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Tone Profile", style = MaterialTheme.typography.bodyMedium)
                        Spacer(Modifier.weight(1f))
                        Box {
                            OutlinedButton(onClick = { profileMenu = true }) { Text(recipe.toneProfile.label) }
                            DropdownMenu(expanded = profileMenu, onDismissRequest = { profileMenu = false }) {
                                FilmLab.ToneProfile.entries.forEach { tp ->
                                    DropdownMenuItem(text = { Text(tp.label) }, onClick = { profileMenu = false; mutate { it.copy(toneProfile = tp) } })
                                }
                            }
                        }
                    }

                    if (!isBW) {
                        LabSlider("Auto Color", recipe.autoColor, 0.0..100.0, 78.0, "%") { v -> mutate { it.copy(autoColor = v) } }
                    }
                    LabSlider("Border Buffer", recipe.borderBuffer, 0.0..30.0, 6.0, "%", onFinished = { triggerReanalyze() }) { v ->
                        mutate { it.copy(borderBuffer = v) }
                    }

                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        OutlinedButton(onClick = { triggerReanalyze() }, enabled = !analyzing, modifier = Modifier.weight(1f)) {
                            if (analyzing) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                            else Icon(Icons.Default.Refresh, null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp)); Text("Re-analyze")
                        }
                        OutlinedButton(onClick = {
                            mutate { r -> FilmLab.Recipe(filmType = r.filmType, borderBuffer = r.borderBuffer, analysis = r.analysis) }
                        }) { Text("Reset Look") }
                    }
                }

                LabTab.TONE -> {
                    LabSlider("Brightness", recipe.brightness, -100.0..100.0, 0.0) { v -> mutate { it.copy(brightness = v) } }
                    LabSlider("Contrast", recipe.contrast, -100.0..100.0, 0.0) { v -> mutate { it.copy(contrast = v) } }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                    LabSlider("Highlights", recipe.highlights, -100.0..100.0, 0.0) { v -> mutate { it.copy(highlights = v) } }
                    LabSlider("Shadows", recipe.shadows, -100.0..100.0, 0.0) { v -> mutate { it.copy(shadows = v) } }
                    LabSlider("Whites", recipe.whites, -100.0..100.0, 0.0) { v -> mutate { it.copy(whites = v) } }
                    LabSlider("Blacks", recipe.blacks, -100.0..100.0, 0.0) { v -> mutate { it.copy(blacks = v) } }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                    LabSlider("White Clip", recipe.whiteClip, -50.0..50.0, 0.0) { v -> mutate { it.copy(whiteClip = v) } }
                    LabSlider("Black Clip", recipe.blackClip, -50.0..50.0, 0.0) { v -> mutate { it.copy(blackClip = v) } }
                    if (!isBW) {
                        HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                        LabSlider("Saturation", recipe.saturation, -100.0..100.0, 8.0) { v -> mutate { it.copy(saturation = v) } }
                    }
                }

                LabTab.COLOR -> {
                    LabSlider("Warmth", recipe.warmth, -100.0..100.0, 0.0, left = "Blue", right = "Yellow") { v -> mutate { it.copy(warmth = v) } }
                    LabSlider("Tint", recipe.tint, -100.0..100.0, 0.0, left = "Green", right = "Magenta") { v -> mutate { it.copy(tint = v) } }
                    LabSlider("Auto Color", recipe.autoColor, 0.0..100.0, 78.0, "%") { v -> mutate { it.copy(autoColor = v) } }
                    LabSlider("Saturation", recipe.saturation, -100.0..100.0, 8.0) { v -> mutate { it.copy(saturation = v) } }
                    OutlinedButton(onClick = {
                        mutate { it.copy(warmth = 0.0, tint = 0.0, shadowWarmth = 0.0, shadowTint = 0.0, midWarmth = 0.0, midTint = 0.0, highWarmth = 0.0, highTint = 0.0) }
                    }) { Text("Reset Color Balance") }
                }

                LabTab.SPLIT -> {
                    Text("Shadows", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    LabSlider("Blue / Yellow", recipe.shadowWarmth, -50.0..50.0, 0.0) { v -> mutate { it.copy(shadowWarmth = v) } }
                    LabSlider("Green / Magenta", recipe.shadowTint, -50.0..50.0, 0.0) { v -> mutate { it.copy(shadowTint = v) } }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                    Text("Midtones", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    LabSlider("Blue / Yellow", recipe.midWarmth, -50.0..50.0, 0.0) { v -> mutate { it.copy(midWarmth = v) } }
                    LabSlider("Green / Magenta", recipe.midTint, -50.0..50.0, 0.0) { v -> mutate { it.copy(midTint = v) } }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                    Text("Highlights", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    LabSlider("Blue / Yellow", recipe.highWarmth, -50.0..50.0, 0.0) { v -> mutate { it.copy(highWarmth = v) } }
                    LabSlider("Green / Magenta", recipe.highTint, -50.0..50.0, 0.0) { v -> mutate { it.copy(highTint = v) } }
                }
            }
        }

        HorizontalDivider(color = Color.White.copy(alpha = 0.12f))
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            OutlinedButton(onClick = { state.cancelFilmLab() }) { Text("Cancel") }
            if ((state.filmLabSession?.photos?.size ?: 0) > 1) {
                OutlinedButton(onClick = { state.syncFilmLabLook(photo) }) { Text("Sync Roll") }
            }
            Spacer(Modifier.weight(1f))
            Button(onClick = { state.commitFilmLab() }) { Text("Apply", fontWeight = FontWeight.SemiBold) }
        }
    }
}

@Composable
private fun LabSlider(
    title: String,
    value: Double,
    range: ClosedFloatingPointRange<Double>,
    defaultValue: Double,
    unit: String = "",
    left: String? = null,
    right: String? = null,
    onFinished: (() -> Unit)? = null,
    onChange: (Double) -> Unit
) {
    Column {
        Row(
            modifier = Modifier.fillMaxWidth().clickable {
                onChange(defaultValue)
                onFinished?.invoke()
            },
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Text(title, style = MaterialTheme.typography.bodyMedium)
            val iv = value.roundToInt()
            val sign = if (iv > 0 && range.start < 0) "+" else ""
            Text("$sign$iv$unit", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Slider(
            value = value.toFloat().coerceIn(range.start.toFloat(), range.endInclusive.toFloat()),
            onValueChange = { onChange(it.roundToInt().toDouble()) },
            onValueChangeFinished = { onFinished?.invoke() },
            valueRange = range.start.toFloat()..range.endInclusive.toFloat()
        )
        if (left != null && right != null) {
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(left, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(right, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}
