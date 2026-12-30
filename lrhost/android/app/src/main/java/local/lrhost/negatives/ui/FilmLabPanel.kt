package local.lrhost.negatives.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Redo
import androidx.compose.material.icons.automirrored.filled.Undo
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import local.lrhost.negatives.engine.NativeBridge
import local.lrhost.negatives.engine.DustMarks
import local.lrhost.negatives.engine.FilmLab
import local.lrhost.negatives.engine.FilmPrint
import local.lrhost.negatives.engine.PrintTools
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import kotlin.math.roundToInt

private enum class LabTab(val label: String, val icon: ImageVector) {
    FILM("Film", Icons.Default.CameraRoll), TONE("Light", Icons.Default.WbSunny), COLOR("Colour", Icons.Default.Palette), CURVE("Curve", Icons.Default.ShowChart),
    DETAIL("Detail", Icons.Default.Details), LOCAL("Dodge/Burn", Icons.Default.Tonality), SPLIT("Split", Icons.Default.Contrast), REPAIR("Repair", Icons.Default.Healing);
    /** Only with Film Lab 2. */
    val needsPrint: Boolean get() = this == CURVE || this == DETAIL || this == LOCAL || this == REPAIR
}

@Composable
fun FilmLabPanelView(photo: PhotoModel, state: NegativesAppState, modifier: Modifier = Modifier) {
    val scope = rememberCoroutineScope()
    var tab by remember { mutableStateOf(LabTab.FILM) }
    var analyzing by remember { mutableStateOf(false) }
    val recipe = photo.filmLab ?: FilmLab.Recipe()
    val isBW = recipe.filmType == FilmLab.FilmType.BW
    // Film Lab 2; null while this photo uses the older conversion
    val print = remember(recipe.print) { FilmPrint.parse(recipe.print) }

    LaunchedEffect(isBW, print != null) {
        if (print == null && tab.needsPrint) tab = LabTab.FILM
        else if (isBW && (tab == LabTab.COLOR || tab == LabTab.SPLIT)) tab = LabTab.TONE
        else if (print != null && tab == LabTab.SPLIT) tab = LabTab.COLOR
    }
    DisposableEffect(Unit) { onDispose { state.greyPick = false; state.dustTool = null; state.hairFrom = null; state.lightAt = null; state.showClipping = false } }
    LaunchedEffect(photo.id) { state.hairFrom = null; state.lightAt = null }

    fun mutate(block: (FilmLab.Recipe) -> FilmLab.Recipe) {
        state.updateFilmLab(photo, block(photo.filmLab ?: recipe))
    }

    fun change(f: (FilmPrint) -> FilmPrint) {
        val q = FilmPrint.parse(photo.filmLab?.print) ?: return
        mutate { it.copy(print = f(q).text) }
    }

    fun tool(f: (PrintTools) -> PrintTools) = change { it.with(f(it.tools)) }

    fun useFilmLab2(on: Boolean) {
        if (on == (print != null) || analyzing) return
        if (!on) { mutate { it.copy(print = null) }; return }
        analyzing = true
        scope.launch {
            try { state.learnFilm(listOf(photo)) } finally { analyzing = false; state.plugProgress = "" }
        }
    }

    fun triggerReanalyze() {
        analyzing = true
        scope.launch {
            try { state.reanalyzeFilmLab(photo) } finally { analyzing = false }
        }
    }

    Column(modifier = modifier.background(FilmSurface)) {
        val visibleTabs = LabTab.entries.filter { !(print == null && it.needsPrint) && !(isBW && (it == LabTab.COLOR || it == LabTab.SPLIT)) && !(print != null && it == LabTab.SPLIT) }
        SecondaryScrollableTabRow(selectedTabIndex = visibleTabs.indexOf(tab).coerceAtLeast(0), containerColor = FilmSurface, edgePadding = 6.dp, minTabWidth = 60.dp) {
            visibleTabs.forEach { t ->
                Tab(selected = tab == t, onClick = { tab = t }, modifier = Modifier.height(56.dp), selectedContentColor = FilmAmber, unselectedContentColor = MaterialTheme.colorScheme.onSurfaceVariant) {
                    Icon(t.icon, null, Modifier.size(20.dp))
                    Text(t.label, style = MaterialTheme.typography.labelSmall, maxLines = 1, modifier = Modifier.padding(horizontal = 8.dp))
                }
            }
        }
        if (print != null && tab != LabTab.CURVE && tab != LabTab.REPAIR) HistogramView(photo, state, isBW, Modifier.padding(start = 14.dp, end = 14.dp, top = 6.dp))

        val scroll = rememberScrollState()
        LaunchedEffect(tab) { scroll.scrollTo(0); state.greyPick = false; state.dustTool = null; state.hairFrom = null; state.lightAt = null }
        Column(
            modifier = Modifier.weight(1f).verticalScroll(scroll).padding(horizontal = 14.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            if (tab == LabTab.FILM) {
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    listOf(true to "Film Lab 2", false to "Classic").forEachIndexed { i, (on, label) ->
                        SegmentedButton(selected = (print != null) == on, onClick = { useFilmLab2(on) }, enabled = !analyzing,
                            shape = SegmentedButtonDefaults.itemShape(i, 2)) { Text(label) }
                    }
                }
            }
            if (print != null && tab == LabTab.FILM) DraftButton(photo.id, { state.filmLabSession?.usedDrafts?.add(photo.id) }, ::change)
            if (print?.old == true && tab == LabTab.FILM) {
                Button(onClick = { state.renewFilmLab() }, enabled = !analyzing, modifier = Modifier.fillMaxWidth()) {
                    Icon(Icons.Default.AutoAwesome, null, modifier = Modifier.size(16.dp)); Spacer(Modifier.width(6.dp)); Text("Use New Colours")
                }
                Text("This edit uses the earlier tone controls. Update selected photos for the new highlight response. Your sliders stay.", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (print?.oldTone == true && tab == LabTab.TONE) {
                OutlinedButton(onClick = { tool { it.copy(tone = 2) } }, modifier = Modifier.fillMaxWidth()) { Text("Use New Shadows, Whites and Blacks") }
                Text("This edit keeps the sliders of 3.9, which could crush blacks and shift their colour. The new ones keep every step. Check the photo afterwards.", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (tab == LabTab.REPAIR && print != null) Repairs(photo, state, print, ::change)
            else if (tab == LabTab.CURVE && print != null) CurveEditor(photo, state, print.tools, isBW, ::tool)
            else if (tab == LabTab.DETAIL && print != null) DetailTab(print, photo.shot?.info?.period == 6, ::change)
            else if (tab == LabTab.LOCAL && print != null) LightsView(photo, state, print.tools, isBW, ::tool)
            else if (print != null) FilmLab2Tab(tab, print, isBW, analyzing, state.greyPick, ::change,
                filmType = { ft -> mutate { r -> r.copy(filmType = ft, print = FilmPrint.parse(r.print)?.withBw(ft == FilmLab.FilmType.BW)?.text) } },
                pickGrey = { state.greyPick = !state.greyPick },
                relearn = ::triggerReanalyze,
                styles = { Styles(photo, state, print, isBW, ::change) }
            ) else when (tab) {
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

                LabTab.REPAIR, LabTab.CURVE, LabTab.DETAIL, LabTab.LOCAL -> Unit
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
            IconButton(onClick = { state.undoFilmLab(photo) }, enabled = state.canUndo(photo)) { Icon(Icons.AutoMirrored.Filled.Undo, "Undo") }
            IconButton(onClick = { state.redoFilmLab(photo) }, enabled = state.canRedo(photo)) { Icon(Icons.AutoMirrored.Filled.Redo, "Redo") }
            Spacer(Modifier.weight(1f))
            Button(onClick = { state.commitFilmLab() }, enabled = !analyzing && !state.plugBusy) { Text("Apply", fontWeight = FontWeight.SemiBold) }
        }
    }
}

/** Ready-made and own styles, and matching the photo next to this one. */
@Composable
private fun Styles(photo: PhotoModel, state: NegativesAppState, print: FilmPrint, isBW: Boolean, change: ((FilmPrint) -> FilmPrint) -> Unit) {
    var menu by remember { mutableStateOf(false) }
    var match by remember { mutableStateOf(false) }
    var name by remember { mutableStateOf<String?>(null) }
    val ready = remember(isBW) { FilmPrint.styles(isBW) }
    val mine = state.sliderPresets.filter { it.isFilmStyle }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
        Box(Modifier.weight(1f)) {
            OutlinedButton(onClick = { menu = true }, modifier = Modifier.fillMaxWidth()) {
                Icon(Icons.Default.FilterVintage, null, modifier = Modifier.size(16.dp)); Spacer(Modifier.width(6.dp)); Text("Style")
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                ready.forEachIndexed { i, n -> DropdownMenuItem(text = { Text(n) }, onClick = { menu = false; change { it.withStyle(i) } }) }
                if (mine.isNotEmpty()) HorizontalDivider()
                mine.forEach { s ->
                    DropdownMenuItem(text = { Text(s.name) }, onClick = { menu = false; change { it.withStyle(s) } }, trailingIcon = {
                        IconButton(onClick = { menu = false; state.saveSliderPresets(state.sliderPresets.filter { it.id != s.id }) }) { Icon(Icons.Default.Delete, "Delete ${s.name}") }
                    })
                }
                HorizontalDivider()
                DropdownMenuItem(text = { Text("Save as Style…") }, onClick = { menu = false; name = "" })
            }
        }
        Box(Modifier.weight(1f)) {
            OutlinedButton(onClick = { match = true }, modifier = Modifier.fillMaxWidth()) {
                Icon(Icons.Default.Compare, null, modifier = Modifier.size(16.dp)); Spacer(Modifier.width(6.dp)); Text("Match")
            }
            DropdownMenu(expanded = match, onDismissRequest = { match = false }) {
                DropdownMenuItem(text = { Text("Photo Before") }, onClick = { match = false; state.matchFilmLab(photo, -1) })
                DropdownMenuItem(text = { Text("Photo After") }, onClick = { match = false; state.matchFilmLab(photo, 1) })
            }
        }
    }
    name?.let { typed ->
        AlertDialog(
            onDismissRequest = { name = null },
            title = { Text("Save as Style") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Keeps the look and sliders, not exposure or Correct Light. It reaches your other devices when they sync.")
                    OutlinedTextField(typed, { name = it }, label = { Text("Name") }, singleLine = true)
                }
            },
            confirmButton = {
                TextButton(enabled = typed.isNotBlank(), onClick = { state.saveSliderPresets(state.sliderPresets + print.preset(typed.trim().take(60))); name = null }) { Text("Save") }
            },
            dismissButton = { TextButton(onClick = { name = null }) { Text("Cancel") } }
        )
    }
}

/** The controls of Film Lab 2: the same ones, names and ranges as on iPhone and iPad. */
@Composable
private fun FilmLab2Tab(
    tab: LabTab, print: FilmPrint, isBW: Boolean, busy: Boolean, picking: Boolean,
    change: ((FilmPrint) -> FilmPrint) -> Unit, filmType: (FilmLab.FilmType) -> Unit, pickGrey: () -> Unit, relearn: () -> Unit, styles: @Composable () -> Unit
) {
    @Composable
    fun slider(title: String, s: FilmPrint.Slider, range: ClosedFloatingPointRange<Double> = -100.0..100.0, scale: Double = 100.0, unit: String = "", left: String? = null, right: String? = null) =
        LabSlider(title, print[s] * scale, range, s.normal * scale, unit, left, right) { v -> change { it.with(s, v / scale) } }

    val line = Color.White.copy(alpha = 0.1f)
    when (tab) {
        LabTab.FILM -> {
            val kinds = FilmLab.FilmType.entries
            SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                kinds.forEachIndexed { i, ft ->
                    SegmentedButton(selected = isBW == (ft == FilmLab.FilmType.BW), onClick = { filmType(ft) },
                        shape = SegmentedButtonDefaults.itemShape(i, kinds.size)) { Text(ft.label) }
                }
            }
            if (!isBW) {
                Text("Look", style = MaterialTheme.typography.bodyMedium)
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    FilmPrint.Look.entries.forEachIndexed { i, l ->
                        SegmentedButton(selected = print.look == l, onClick = { change { it.with(l) } },
                            shape = SegmentedButtonDefaults.itemShape(i, FilmPrint.Look.entries.size)) { Text(l.title, maxLines = 1) }
                    }
                }
                if (print.look != FilmPrint.Look.ACCURATE) {
                    LabSlider("Look Strength", (1 - print[FilmPrint.Slider.LOOK_LESS]) * 100, 0.0..100.0, 100.0, "%") { v -> change { it.with(FilmPrint.Slider.LOOK_LESS, 1 - v / 100) } }
                }
            }
            styles()
            slider("Exposure", FilmPrint.Slider.EXPOSURE, scale = 50.0)
            slider("Contrast", FilmPrint.Slider.CONTRAST)
            if (!isBW) {
                OutlinedButton(onClick = pickGrey, modifier = Modifier.fillMaxWidth()) {
                    Icon(Icons.Default.Colorize, null, tint = if (picking) FilmAmber else LocalContentColor.current, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(if (picking) "Tap something grey in the photo" else "Set Grey")
                }
                Text("Colours come from the whole roll. Film: ${print.film}.", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (print.room > 0.7) {
                val times = Math.pow(2.0, Math.floor(print.room * 2) / 2)
                Text("This scan used little of the sensor. About ${times.roundToInt()}× the shutter time would give cleaner colours.", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                OutlinedButton(onClick = relearn, enabled = !busy, modifier = Modifier.weight(1f)) {
                    if (busy) { CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp); Spacer(Modifier.width(6.dp)) }
                    Text("Learn Film Again")
                }
                OutlinedButton(onClick = { change { it.reset() }; relearn() }, enabled = !busy) { Text("Reset Look") }
            }
        }

        LabTab.TONE -> {
            slider("Exposure", FilmPrint.Slider.EXPOSURE, scale = 50.0)
            slider("Contrast", FilmPrint.Slider.CONTRAST)
            HorizontalDivider(color = line)
            slider("Highlights", FilmPrint.Slider.HIGHLIGHTS, left = "Recover", right = "Brighten")
            if (print.old) OutlinedButton(onClick = { change { it.renewed() } }) { Text("Update tone controls for this photo") }
            slider("Shadows", FilmPrint.Slider.SHADOWS)
            slider("Whites", FilmPrint.Slider.WHITES, left = "Faded", right = "Bright")
            slider("Blacks", FilmPrint.Slider.BLACKS, left = "Deep", right = "Faded")
            if (isBW) {
                HorizontalDivider(color = line)
                slider("Toning", FilmPrint.Slider.WARMTH, left = "Cold", right = "Sepia")
                slider("Toning Tint", FilmPrint.Slider.TINT, left = "Green", right = "Magenta")
                slider("Shadow Toning", FilmPrint.Slider.SHADOW_WARMTH, left = "Cold", right = "Sepia")
                slider("Highlight Toning", FilmPrint.Slider.HIGHLIGHT_WARMTH, left = "Cold", right = "Sepia")
            }
        }

        else -> {
            Row {
                TextButton(onClick = { change { it.with(FilmPrint.Slider.WARMTH, 0.0) } }) { Text("Neutral") }
                TextButton(onClick = { change { it.with(FilmPrint.Slider.WARMTH, 0.1) } }) { Text("Warm +10") }
            }
            slider("Warmth", FilmPrint.Slider.WARMTH, left = "Blue", right = "Yellow")
            slider("Tint", FilmPrint.Slider.TINT, left = "Green", right = "Magenta")
            slider("Correct Light", FilmPrint.Slider.LIGHT, 0.0..100.0, unit = "%", left = "Keep the mood", right = "Neutral")
            HorizontalDivider(color = line)
            slider("Shadow Warmth", FilmPrint.Slider.SHADOW_WARMTH, left = "Blue", right = "Yellow")
            slider("Shadow Tint", FilmPrint.Slider.SHADOW_TINT, left = "Green", right = "Magenta")
            slider("Highlight Warmth", FilmPrint.Slider.HIGHLIGHT_WARMTH, left = "Blue", right = "Yellow")
            slider("Highlight Tint", FilmPrint.Slider.HIGHLIGHT_TINT, left = "Green", right = "Magenta")
            HorizontalDivider(color = line)
            slider("Saturation", FilmPrint.Slider.SATURATION)
            LabSlider("Vibrance", print.tools.vibrance * 100, -100.0..100.0, 0.0, left = "Muted", right = "Quiet colours first") { v -> change { it.with(it.tools.copy(vibrance = v / 100)) } }
            slider("Skies", FilmPrint.Slider.SKIES, left = "Cyan", right = "Deep blue")
            slider("Stone and Skin", FilmPrint.Slider.STONE, left = "Pink", right = "Golden")
            slider("Greens", FilmPrint.Slider.LEAVES, left = "Muted", right = "Rich")
            HorizontalDivider(color = line)
            MixerView(print.tools) { f -> change { it.with(f(it.tools)) } }
        }
    }
}

@Composable
internal fun LabSlider(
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

@Composable
private fun DustByHand(photo: PhotoModel, state: NegativesAppState) {
    val marks = remember(photo.id, photo.version) { DustMarks.of(photo.settings) }
    Text("Remove by hand")
    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
        listOf(null to "Off", NegativesAppState.DustTool.DOT to "Dust", NegativesAppState.DustTool.HAIR to "Hair").forEachIndexed { i, (t, label) ->
            SegmentedButton(selected = state.dustTool == t, onClick = { state.dustTool = t; state.hairFrom = null; if (t != null) state.greyPick = false },
                shape = SegmentedButtonDefaults.itemShape(i, 3)) { Text(label) }
        }
    }
    state.dustTool?.let { t ->
        Text(when {
            t == NegativesAppState.DustTool.DOT -> "Zoom in and tap the dust. Tap a ring to bring that spot back."
            state.hairFrom == null -> "Zoom in and tap one end of the hair. For a curved hair, do it in pieces."
            else -> "Now tap the other end."
        }, style = MaterialTheme.typography.bodySmall)
    }
    if (marks.list.isNotEmpty()) {
        Text(if (marks.list.size == 1) "1 mark removed" else "${marks.list.size} marks removed", style = MaterialTheme.typography.bodySmall)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(onClick = { state.setDust(photo, DustMarks(marks.list.dropLast(1))) }) { Text("Undo Last") }
            OutlinedButton(onClick = { state.setDust(photo, DustMarks()) }) { Text("Bring All Back") }
        }
    }
    if (state.dustTool != null) LabSlider("Size", state.dustSize, 5.0..40.0, 14.0) { v -> state.dustSize = v }
}

@Composable
private fun Repairs(photo: PhotoModel, state: NegativesAppState, p: FilmPrint, change: ((FilmPrint) -> FilmPrint) -> Unit) {
    val info = photo.shot?.info ?: return
    val scope = rememberCoroutineScope()
    var report by remember(photo.id, p.text) { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    Text(info.model + if (info.period == 6) " · X-Trans" else " · Bayer", fontWeight = FontWeight.Bold)
    DustByHand(photo, state)
    for ((s, title) in listOf(FilmPrint.Slider.DUST to "Dust and hairs", FilmPrint.Slider.FRINGE to "Lens colour fringes")) {
        Text(title)
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
            listOf("Off", "Auto", "On").forEachIndexed { i, label ->
                SegmentedButton(selected = p[s] == i - 1.0, onClick = { change { it.with(s, i - 1.0) } },
                    shape = SegmentedButtonDefaults.itemShape(i, 3)) { Text(label) }
            }
        }
    }
    Text("Auto follows Clean up film scans on X-Trans. Zoom in to check the full scan. Automatic dust removal leaves detailed areas such as faces alone. Use Dust or Hair above for those.", style = MaterialTheme.typography.bodySmall)
    for ((s, title) in listOf(FilmPrint.Slider.CHROMA to "Colour noise", FilmPrint.Slider.GRAIN to "Smooth grain")) {
        LabSlider(title, p[s]*100, 0.0..100.0, 0.0, "%") { v -> change { it.with(s, v/100) } }
    }
    Text("Leave Smooth grain at zero to keep texture. Isolated sensor pixels are checked on X-Trans and updated Bayer conversions.", style = MaterialTheme.typography.bodySmall)
    OutlinedButton(enabled = !busy, onClick = {
        val quality = FilmPrint.fileQuality(photo.settings, true, state.exportOptions.clean, info.period)
        busy = true
        scope.launch {
            try {
                val r = withContext(Dispatchers.IO) {
                    state.engine?.withRaw(photo.src.file, DustMarks.text(photo.settings)) { h, _, _ -> NativeBridge.nativeScanReport(h, quality) }
                }
                report = if (r == null) "Scan unavailable" else "Sensor map • ${r[0]} spots, ${r[1]} pixels corrected\nThis frame • ${r[2]} isolated pixel candidates, ${r[3]} dust marks repaired" + if (r[4] != 0) "\nLens fringes corrected" else ""
            } catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (e: Exception) { report = e.message ?: "Scan unavailable" }
            finally { busy = false }
        }
    }) { Text(if (busy) "Checking…" else "Check this scan") }
    if (report.isNotEmpty()) Text(report)
    TextButton(onClick = { change { it.with(FilmPrint.Slider.DUST, 0.0).with(FilmPrint.Slider.FRINGE, 0.0)
        .with(FilmPrint.Slider.CHROMA, 0.0).with(FilmPrint.Slider.GRAIN, 0.0).withDetail(70.0) } }) { Text("Reset repairs") }
}
