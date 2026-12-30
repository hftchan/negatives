package local.lrhost.negatives.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import local.lrhost.negatives.engine.*
import local.lrhost.negatives.gpu.DevelopRenderer
import local.lrhost.negatives.gpu.DevelopSurfaceView
import local.lrhost.negatives.state.AppPhase
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import local.lrhost.negatives.state.RollModel
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.min

private enum class EditorTool { NONE, CROP, BORDER }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EditorScreen(
    roll: RollModel,
    state: NegativesAppState,
    onBack: () -> Unit
) {
    val photo = state.currentPhoto ?: roll.photos.firstOrNull() ?: return
    val scope = rememberCoroutineScope()
    val config = LocalConfiguration.current
    val isWide = config.screenWidthDp >= 640 && config.screenWidthDp > config.screenHeightDp

    var tool by remember { mutableStateOf(EditorTool.NONE) }
    var bareNegative by remember { mutableStateOf(false) }
    var zoom by remember(photo.id) { mutableFloatStateOf(1f) }
    var panX by remember(photo.id) { mutableFloatStateOf(0f) }
    var panY by remember(photo.id) { mutableFloatStateOf(0f) }
    var allWB by remember { mutableStateOf(true) }

    // Crop & Straighten draft state
    var cropL by remember(photo.id) { mutableDoubleStateOf(photo.crop[0]) }
    var cropT by remember(photo.id) { mutableDoubleStateOf(photo.crop[1]) }
    var cropR by remember(photo.id) { mutableDoubleStateOf(photo.crop[2]) }
    var cropB by remember(photo.id) { mutableDoubleStateOf(photo.crop[3]) }
    var cropRatio by remember { mutableStateOf(CropRatio.FREE) }
    var cropAll by remember { mutableStateOf(false) }
    var straightenTab by remember { mutableStateOf(false) }
    var draftAngle by remember(photo.id) { mutableDoubleStateOf(photo.framing.angle) }
    var draftStretch by remember(photo.id) { mutableDoubleStateOf(photo.framing.stretch) }

    // A/B Compare & Versions
    var compareRef by remember { mutableStateOf<Pair<String, Pair<PhotoModel, DevelopPlan>>?>(null) }
    var showVersionMenu by remember { mutableStateOf(false) }
    var savingVersion by remember { mutableStateOf(false) }
    var versionName by remember { mutableStateOf("") }
    var showConvertMenu by remember { mutableStateOf(false) }

    val glViewRef = remember { mutableStateOf<DevelopSurfaceView?>(null) }
    val glView = glViewRef.value // appears after the first pass, and is another one after a change of layout: both effects below wait for it
    var glContexts by remember { mutableIntStateOf(0) }

    // Bind GPU upload/drop callbacks + decode active photo (Level 1 -> Level 2 -> Level 3 on zoom) + Pixel 6 Pro neighbor prefetch!
    DisposableEffect(state) {
        state.onGpuUpload = { id, pic, lvl, marks ->
            glViewRef.value?.let { v ->
                v.renderer.queueUpload(id, pic, lvl, marks)
                v.requestRender()
            } ?: pic.close()
        }
        state.onGpuDrop = { id -> glViewRef.value?.renderer?.dropPhoto(id) }
        onDispose {
            state.onGpuUpload = null
            state.onGpuDrop = null
        }
    }

    LaunchedEffect(photo.id, photo.shot, glView, glContexts) {
        if (glView == null) return@LaunchedEffect
        val eng = state.engine ?: return@LaunchedEffect
        val shot = photo.shot ?: return@LaunchedEffect
        // Instant level 1 from thumb, then sharp level 2 (2200 px), plus predictive neighbor prefetch!
        shot.thumb?.readBytes()?.let { bytes ->
            Pic.fromBytes(bytes, shot.thumb.w, shot.thumb.h)?.let { copy ->
                state.onGpuUpload?.invoke(photo.id, copy, 1, "")
            }
        }
        // the marks can change while this runs: then once more
        do {
            val marks = DustMarks.text(photo.settings)
            withContext(Dispatchers.IO) {
                runCatching { eng.pixelsBig(photo.src, marks) }.onSuccess { big ->
                    withContext(Dispatchers.Main) { state.onGpuUpload?.invoke(photo.id, big, 2, marks) }
                }
            }
        } while (marks != DustMarks.text(photo.settings))
        state.prefetchNeighbors(photo)
    }

    // Dust and hairs were tapped away, or came back
    val dust = remember(photo.id, photo.version) { DustMarks.text(photo.settings) }
    LaunchedEffect(photo.id, dust) {
        val eng = state.engine ?: return@LaunchedEffect
        val renderer = glViewRef.value?.renderer ?: return@LaunchedEffect
        if (!renderer.hasLevel(photo.id, 2) || renderer.hasLevel(photo.id, 3) || renderer.marksOf(photo.id) == dust) return@LaunchedEffect
        withContext(Dispatchers.IO) {
            runCatching { eng.pixelsBig(photo.src, dust) }.onSuccess { big ->
                withContext(Dispatchers.Main) { state.onGpuUpload?.invoke(photo.id, big, 2, dust) }
            }
        }
    }

    // Load Level 3 full 24MP sensor texture when user pinches past 1.8x zoom!
    val quality = remember(photo.id, photo.version, state.exportOptions.clean, photo.shot) { FilmPrint.fileQuality(photo.settings, false, state.exportOptions.clean, photo.shot?.info?.period ?: 6) }
    LaunchedEffect(photo.id, zoom > 1.8f, quality, dust, glView, glContexts) {
        if (zoom <= 1.8f && glViewRef.value?.renderer?.hasLevel(photo.id, 3) != true) return@LaunchedEffect
        val eng = state.engine ?: return@LaunchedEffect
        val renderer = glViewRef.value?.renderer
        if (renderer?.hasLevel(photo.id, 3) == true && renderer.fullMade == Pair(photo.id, quality) && renderer.marksOf(photo.id) == dust) return@LaunchedEffect
        delay(150) // the slider may still be moving
        withContext(Dispatchers.IO) {
            runCatching { eng.fullHalf(photo.src, quality, dust).first }.onSuccess { full ->
                withContext(Dispatchers.Main) { renderer?.fullMade = Pair(photo.id, quality); state.onGpuUpload?.invoke(photo.id, full, 3, dust) }
            }
        }
    }

    // Push live draw parameters (+ Split A/B Compare) into OpenGL ES 3.2 renderer
    val plan = state.planFor(photo)
    val redrawTick = state.gpuRedrawTick
    val activeFraming = if (tool == EditorTool.CROP) Framing(draftAngle, draftStretch) else photo.framing
    val effCrop = if (tool == EditorTool.CROP && !straightenTab) doubleArrayOf(0.0, 0.0, 1.0, 1.0)
    else if (tool == EditorTool.CROP) doubleArrayOf(cropL, cropT, cropR, cropB)
    else photo.crop

    LaunchedEffect(photo.id, photo.version, photo.rot, activeFraming, effCrop.contentHashCode(), zoom, panX, panY, bareNegative, redrawTick, plan, compareRef, glView, state.showClipping) {
        val v = glView ?: return@LaunchedEffect
        v.renderer.clipping = state.showClipping
        val px = photo.pixels
        val asp = if (px.second > 0) px.first.toDouble() / px.second.toDouble() else 1.5
        v.renderer.currentDraw = DevelopRenderer.DrawRequest(
            photoId = photo.id,
            plan = plan,
            cropLeft = effCrop[0].toFloat(), cropTop = effCrop[1].toFloat(),
            cropRight = effCrop[2].toFloat(), cropBottom = effCrop[3].toFloat(),
            rot = photo.rot,
            framing = activeFraming,
            aspect = asp,
            zoom = zoom, panX = panX, panY = panY,
            bareNegative = bareNegative
        )
        v.renderer.compareDraw = compareRef?.let { (_, pair) ->
            val (refPhoto, refPlan) = pair
            val rc = refPhoto.crop
            val rpx = refPhoto.pixels
            val rasp = if (rpx.second > 0) rpx.first.toDouble() / rpx.second.toDouble() else 1.5
            DevelopRenderer.DrawRequest(
                photoId = refPhoto.id,
                plan = refPlan,
                cropLeft = rc[0].toFloat(), cropTop = rc[1].toFloat(),
                cropRight = rc[2].toFloat(), cropBottom = rc[3].toFloat(),
                rot = refPhoto.rot,
                framing = refPhoto.framing,
                aspect = rasp,
                zoom = zoom, panX = panX, panY = panY,
                bareNegative = false
            )
        }
        v.requestRender()
    }

    fun stepPhoto(delta: Int) {
        if (tool != EditorTool.NONE) return
        val idx = roll.photos.indexOf(photo)
        val next = roll.photos.getOrNull(idx + delta) ?: return
        state.currentPhoto = next
        if (state.plugWindows.isNotEmpty()) next.eid?.let { state.engine?.callLua("LR.catalog.active=LR.catalog.photos[$it]") }
    }

    fun pinComparison(label: String, ver: EditVersion? = null) {
        val shot = photo.shot ?: return
        val sJson = if (ver != null) runCatching { JSONObject(ver.settings) }.getOrNull() ?: photo.settings else photo.settings
        val refPlan = DevelopPlan(shot.profile, shot.neutral, sJson, null)
        shot.thumb?.let { refPlan.finish = refPlan.film?.finish(it, cropBox(sJson), shot.w) }
        compareRef = Pair(label, Pair(photo, refPlan))
        zoom = 1f; panX = 0f; panY = 0f
    }

    Scaffold(
        containerColor = Color.Black,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Black),
                navigationIcon = {
                    if (!state.editingFilm && tool == EditorTool.NONE) {
                        IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
                    }
                },
                title = {
                    Column {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                            if (state.liveSyncConnected) {
                                Box(Modifier.size(7.dp).background(Color(0xFF34C759), CircleShape))
                            }
                            Text(photo.title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        val idx = roll.photos.indexOf(photo) + 1
                        val iso = photo.shot?.info?.iso?.takeIf { it > 0 }?.let { " · ISO ${it.toInt()}" } ?: ""
                        Text("$idx of ${roll.photos.size}$iso", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                },
                actions = {
                    if (tool == EditorTool.NONE) {
                        Box {
                            IconButton(onClick = { showVersionMenu = true }, enabled = photo.shot != null) {
                                Icon(Icons.Default.Compare, "Compare & Versions")
                            }
                            DropdownMenu(expanded = showVersionMenu, onDismissRequest = { showVersionMenu = false }) {
                                DropdownMenuItem(
                                    text = { Text(if (compareRef == null) "Pin for A/B Compare" else "Replace Reference") },
                                    leadingIcon = { Icon(Icons.Default.Compare, null) },
                                    onClick = { showVersionMenu = false; pinComparison(photo.title) }
                                )
                                if (compareRef != null) {
                                    DropdownMenuItem(
                                        text = { Text("End Comparison") },
                                        leadingIcon = { Icon(Icons.Default.Close, null) },
                                        onClick = { showVersionMenu = false; compareRef = null }
                                    )
                                }
                                if (!state.editingFilm) {
                                    DropdownMenuItem(
                                        text = { Text("Copy Film Lab Look") },
                                        leadingIcon = { Icon(Icons.Default.ContentCopy, null) },
                                        enabled = photo.filmLab != null,
                                        onClick = { showVersionMenu = false; state.copyCurrentFilmLook(photo) }
                                    )
                                    DropdownMenuItem(
                                        text = { Text("Paste Film Lab Look") },
                                        leadingIcon = { Icon(Icons.Default.ContentPaste, null) },
                                        enabled = state.copiedFilmLook != null,
                                        onClick = { showVersionMenu = false; state.pasteFilmLook(photo) }
                                    )
                                    HorizontalDivider()
                                    DropdownMenuItem(
                                        text = { Text("Save Named Version…") },
                                        leadingIcon = { Icon(Icons.Default.BookmarkAdd, null) },
                                        onClick = { showVersionMenu = false; versionName = "Version ${photo.versions.size + 1}"; savingVersion = true }
                                    )
                                    photo.versions.reversed().forEach { v ->
                                        DropdownMenuItem(
                                            text = { Text("Compare: ${v.name}") },
                                            leadingIcon = { Icon(Icons.Default.Compare, null) },
                                            onClick = { showVersionMenu = false; pinComparison(v.name, v) }
                                        )
                                        DropdownMenuItem(
                                            text = { Text("Restore: ${v.name}") },
                                            leadingIcon = { Icon(Icons.Default.History, null) },
                                            onClick = {
                                                showVersionMenu = false
                                                scope.launch {
                                                    runCatching {
                                                        state.saveVersion(photo, "Before ${v.name}")
                                                        state.restoreVersion(v, photo)
                                                    }.onFailure { state.say(it.message ?: "Restore failed") }
                                                }
                                            }
                                        )
                                    }
                                    HorizontalDivider()
                                    ConversionEngine.entries.forEach { eng ->
                                        DropdownMenuItem(
                                            text = { Text("Engine: ${eng.label}") },
                                            leadingIcon = { if (state.engineMode == eng) Icon(Icons.Default.Check, null) },
                                            enabled = eng == ConversionEngine.BUILTIN || state.pluginReady,
                                            onClick = { showVersionMenu = false; state.setEngine(eng); state.say("Engine: ${eng.label}") }
                                        )
                                    }
                                }
                                HorizontalDivider()
                                DropdownMenuItem(
                                    text = { Text(if (state.showFilmstrip) "Hide Filmstrip" else "Show Filmstrip") },
                                    onClick = { showVersionMenu = false; state.setStripVisible(!state.showFilmstrip) }
                                )
                            }
                        }
                        if (!state.editingFilm) {
                            IconButton(onClick = { state.exportChoosing = listOf(photo) }, enabled = photo.eid != null) {
                                Icon(Icons.Default.Share, "Export")
                            }
                        }
                    }
                }
            )
        }
    ) { pad ->
        val canvasBlock: @Composable (Modifier) -> Unit = { mod ->
            Column(modifier = mod) {
                Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                    // Main 120 Hz OpenGL ES 3.2 Mali-G78 Live Canvas
                    AndroidView(
                        factory = { ctx ->
                            DevelopSurfaceView(ctx, state.hw).also { v ->
                                v.renderer.onContextLost = { v.post { glContexts++ } }
                                glViewRef.value = v
                            }
                        },
                        modifier = Modifier
                            .fillMaxSize()
                            .pointerInput(photo.id, tool) {
                                detectTransformGestures { _, pan, zFactor, _ ->
                                    if (tool == EditorTool.NONE) {
                                        val nextZ = (zoom * zFactor).coerceIn(1f, 10f)
                                        zoom = nextZ
                                        if (nextZ > 1.01f) { panX += pan.x; panY += pan.y }
                                        else { panX = 0f; panY = 0f }
                                    }
                                }
                            }
                            .pointerInput(photo.id, tool, allWB, state.dustTool) {
                                val dusting = tool == EditorTool.NONE && state.dustTool != null
                                detectTapGestures(
                                    onTap = { off ->
                                        val picking = tool == EditorTool.BORDER || (tool == EditorTool.NONE && state.greyPick) || dusting
                                        val r = glViewRef.value?.renderer
                                        val req = r?.currentDraw
                                        if (picking && r != null && req != null) {
                                            // while comparing, this photo is the right or lower half
                                            var w = size.width; var h = size.height; var x = off.x; var y = off.y
                                            if (r.compareDraw != null) {
                                                if (w >= h) { x -= (w / 2 + 2).toFloat(); w = w / 2 - 2 } else { y -= (h / 2 + 2).toFloat(); h = h / 2 - 2 }
                                            }
                                            val at = DevelopRenderer.photoPoint(req, photo.shot?.w ?: 0, photo.shot?.h ?: 0, w, h, x, y)
                                            if (at == null) {
                                                state.say("Tap inside the photo")
                                            } else if (tool == EditorTool.BORDER) {
                                                state.pickBorderWhiteBalance(photo, at.first, at.second, allWB)
                                                tool = EditorTool.NONE
                                            } else if (dusting) {
                                                state.tapDust(photo, at.first, at.second, DevelopRenderer.perPixel(req, photo.shot?.w ?: 0, photo.shot?.h ?: 0, w, h) * density)
                                            } else {
                                                state.greyPick = false
                                                state.pickGrey(photo, at.first, at.second)
                                            }
                                        }
                                    },
                                    onDoubleTap = if (dusting) null else {{
                                        if (zoom > 1.1f) { zoom = 1f; panX = 0f; panY = 0f } else { zoom = 3f }
                                    }},
                                    onLongPress = if (dusting) null else {{
                                        if (tool == EditorTool.NONE) bareNegative = !bareNegative
                                    }}
                                )
                            }
                    )

                    // Interactive Crop Overlay & Grid
                    if (tool == EditorTool.CROP) {
                        CropOverlayView(
                            cropL = cropL, cropT = cropT, cropR = cropR, cropB = cropB,
                            grid = state.cropGrid,
                            showFrame = !straightenTab,
                            onChange = { l, t, r, b -> cropL = l; cropT = t; cropR = r; cropB = b }
                        )
                    }

                    // The dust tool: a ring around every mark
                    if (tool == EditorTool.NONE && state.dustTool != null && compareRef == null) {
                        val marks = remember(dust) { DustMarks.of(photo.settings).list }
                        val asp = photo.pixels.let { if (it.second > 0) it.first.toDouble() / it.second else 1.5 }
                        val req = DevelopRenderer.DrawRequest(photoId = photo.id, plan = null,
                            cropLeft = effCrop[0].toFloat(), cropTop = effCrop[1].toFloat(), cropRight = effCrop[2].toFloat(), cropBottom = effCrop[3].toFloat(),
                            rot = photo.rot, framing = activeFraming, aspect = asp, zoom = zoom, panX = panX, panY = panY, bareNegative = false)
                        val from = state.hairFrom
                        Canvas(Modifier.matchParentSize()) {
                            val pw = photo.shot?.w ?: 0; val ph = photo.shot?.h ?: 0; val w = size.width.toInt(); val h = size.height.toInt()
                            val per = DevelopRenderer.perPixel(req, pw, ph, w, h)
                            fun at(x: Double, y: Double) = DevelopRenderer.viewPoint(req, pw, ph, w, h, x, y)?.let { Offset(it.first, it.second) }
                            fun ring(a: Offset, b: Offset, r: Float) {
                                val turn = Math.toDegrees(kotlin.math.atan2((b.y - a.y).toDouble(), (b.x - a.x).toDouble())).toFloat()
                                val corner = Offset(a.x - r, a.y - r); val box = Size((b - a).getDistance() + 2 * r, 2 * r)
                                rotate(turn, a) {
                                    for ((colour, wide) in listOf(Color.Black.copy(alpha = 0.6f) to 3.5f, Color.White to 1.5f))
                                        drawRoundRect(colour, corner, box, androidx.compose.ui.geometry.CornerRadius(r, r), Stroke(wide.dp.toPx()))
                                }
                            }
                            if (per > 0) clipRect {
                                for (m in marks) { val a = at(m.x, m.y); val b = at(m.x2, m.y2); if (a != null && b != null) ring(a, b, max(3.dp.toPx(), (m.r / per).toFloat())) }
                                from?.let { at(it.first, it.second) }?.let { ring(it, it, 5.dp.toPx()) }
                            }
                        }
                    }

                    // Dodge and burn: the dots that move and size the chosen light
                    if (tool == EditorTool.NONE && state.lightAt != null && compareRef == null) {
                        val asp = photo.pixels.let { if (it.second > 0) it.first.toDouble() / it.second else 1.5 }
                        LightHandles(photo, state, DevelopRenderer.DrawRequest(photoId = photo.id, plan = null,
                            cropLeft = effCrop[0].toFloat(), cropTop = effCrop[1].toFloat(), cropRight = effCrop[2].toFloat(), cropBottom = effCrop[3].toFloat(),
                            rot = photo.rot, framing = activeFraming, aspect = asp, zoom = zoom, panX = panX, panY = panY, bareNegative = false))
                    }

                    // A/B Reference Split Badge
                    compareRef?.let { (label, _) ->
                        Surface(
                            color = Color.Black.copy(alpha = 0.7f),
                            shape = CircleShape,
                            modifier = Modifier.align(Alignment.TopStart).padding(10.dp)
                        ) {
                            Row(Modifier.padding(horizontal = 10.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) {
                                Text("Compare · $label", style = MaterialTheme.typography.labelSmall)
                                Spacer(Modifier.width(6.dp))
                                Icon(Icons.Default.Close, null, modifier = Modifier.size(14.dp).clickable { compareRef = null })
                            }
                        }
                    }

                    // Bare negative or busy pill
                    if (state.plugBusy || state.plugProgress.isNotEmpty()) {
                        Surface(color = FilmCard.copy(alpha = 0.9f), shape = CircleShape, modifier = Modifier.align(Alignment.BottomCenter).padding(10.dp)) {
                            Row(Modifier.padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = FilmAmber)
                                Text(state.plugProgress.ifEmpty { "Working…" }, style = MaterialTheme.typography.labelMedium)
                            }
                        }
                    } else if (bareNegative) {
                        Surface(color = FilmCard.copy(alpha = 0.9f), shape = CircleShape, modifier = Modifier.align(Alignment.BottomCenter).padding(10.dp).clickable { bareNegative = false }) {
                            Text("Raw Negative (tap to exit)", style = MaterialTheme.typography.labelMedium, modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp))
                        }
                    } else if (photo.shot == null) {
                        CircularProgressIndicator(modifier = Modifier.align(Alignment.Center), color = FilmAmber)
                    }
                }

                // Filmstrip
                if (tool == EditorTool.NONE && state.showFilmstrip && roll.photos.size > 1) {
                    LazyRow(
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        modifier = Modifier.fillMaxWidth().background(Color.Black)
                    ) {
                        items(roll.photos, key = { it.id }) { q ->
                            Box(
                                modifier = Modifier
                                    .size(50.dp)
                                    .clip(RoundedCornerShape(7.dp))
                                    .border(2.dp, if (q === photo) FilmAmber else Color.Transparent, RoundedCornerShape(7.dp))
                                    .clickable { state.currentPhoto = q }
                            ) {
                                PhotoThumbView(q)
                                if (q.mark.touched) {
                                    Box(Modifier.align(Alignment.BottomEnd).padding(4.dp).size(6.dp).background(if (q.done) FilmAmber else Color.White, CircleShape))
                                }
                            }
                        }
                    }
                }
            }
        }

        val inspectorBlock: @Composable (Modifier) -> Unit = { mod ->
            when {
                state.filmLabSession != null -> FilmLabPanelView(photo, state, mod)
                state.activePanel != null -> PluginPanelView(state.activePanel!!, state, mod)
                tool == EditorTool.BORDER -> Column(
                    modifier = mod.background(FilmSurface).padding(16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Text("Tap the unexposed film border", style = MaterialTheme.typography.titleMedium)
                    if (roll.photos.size > 1) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("Apply white balance to whole roll", modifier = Modifier.weight(1f))
                            Switch(checked = allWB, onCheckedChange = { allWB = it })
                        }
                    }
                    OutlinedButton(onClick = { tool = EditorTool.NONE }) { Text("Cancel") }
                }
                tool == EditorTool.CROP -> Column(
                    modifier = mod.background(FilmSurface).verticalScroll(rememberScrollState()).padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                        SegmentedButton(selected = !straightenTab, onClick = { straightenTab = false }, shape = SegmentedButtonDefaults.itemShape(0, 2)) { Text("Crop") }
                        SegmentedButton(selected = straightenTab, onClick = { straightenTab = true }, shape = SegmentedButtonDefaults.itemShape(1, 2)) { Text("Straighten") }
                    }
                    if (straightenTab) {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text("Angle"); Text("%.1f°".format(draftAngle), color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Slider(value = draftAngle.toFloat(), onValueChange = { draftAngle = it.toDouble() }, valueRange = -15f..15f)
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text("Stretch"); Text("%.1f%%".format(draftStretch), color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Slider(value = draftStretch.toFloat(), onValueChange = { draftStretch = it.toDouble() }, valueRange = -30f..30f)
                    } else {
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            items(CropRatio.entries) { r ->
                                FilterChip(
                                    selected = cropRatio == r,
                                    onClick = {
                                        cropRatio = r
                                        val s = photo.shot
                                        if (s != null) {
                                            val f = r.fit(0.0, 0.0, 1.0, 1.0, s.w, s.h, photo.rot, photo.pixels.second > photo.pixels.first)
                                            cropL = f[0]; cropT = f[1]; cropR = f[2]; cropB = f[3]
                                        }
                                    },
                                    label = { Text(r.label) }
                                )
                            }
                        }
                    }
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Grid", modifier = Modifier.weight(1f))
                        var gMenu by remember { mutableStateOf(false) }
                        Box {
                            OutlinedButton(onClick = { gMenu = true }) { Text(state.cropGrid.label) }
                            DropdownMenu(expanded = gMenu, onDismissRequest = { gMenu = false }) {
                                CropGrid.entries.forEach { g -> DropdownMenuItem(text = { Text(g.label) }, onClick = { gMenu = false; state.setGrid(g) }) }
                            }
                        }
                    }
                    if (roll.photos.count { it.shot != null } > 1) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("Apply to all photos", modifier = Modifier.weight(1f))
                            Switch(checked = cropAll, onCheckedChange = { cropAll = it })
                        }
                    }
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        OutlinedButton(onClick = { tool = EditorTool.NONE }) { Text("Cancel") }
                        OutlinedButton(onClick = { cropL = 0.0; cropT = 0.0; cropR = 1.0; cropB = 1.0; cropRatio = CropRatio.FREE; draftAngle = 0.0; draftStretch = 0.0 }) { Text("Reset") }
                        Button(onClick = {
                            val targets = if (cropAll) roll.photos.filter { it.shot != null } else listOf(photo)
                            for (p in targets) p.framing = Framing(draftAngle, draftStretch)
                            state.preparePhotos(targets, JSONObject().put("CropLeft", cropL).put("CropTop", cropT).put("CropRight", cropR).put("CropBottom", cropB))
                            tool = EditorTool.NONE
                        }) { Text("Done") }
                    }
                }
                else -> Row(
                    modifier = mod.background(FilmSurface).navigationBarsPadding().padding(horizontal = 12.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    IconButton(onClick = {
                        cropL = photo.crop[0]; cropT = photo.crop[1]; cropR = photo.crop[2]; cropB = photo.crop[3]
                        draftAngle = photo.framing.angle; draftStretch = photo.framing.stretch
                        straightenTab = false; zoom = 1f; panX = 0f; panY = 0f; tool = EditorTool.CROP
                    }, enabled = photo.shot != null) { Icon(Icons.Default.Crop, "Crop") }
                    IconButton(onClick = { zoom = 1f; panX = 0f; panY = 0f; tool = EditorTool.BORDER }, enabled = photo.shot != null) {
                        Icon(Icons.Default.Colorize, "Border WB")
                    }
                    IconButton(onClick = { state.rotatePhotos(listOf(photo)) }, enabled = photo.shot != null) {
                        Icon(Icons.Default.RotateRight, "Rotate")
                    }
                    IconButton(onClick = { bareNegative = !bareNegative }, enabled = photo.shot != null) {
                        Icon(if (bareNegative) Icons.Default.VisibilityOff else Icons.Default.Visibility, "Negative Toggle")
                    }
                    Spacer(Modifier.weight(1f))
                    Box {
                        val ready = roll.photos.filter { it.shot != null }
                        Button(
                            enabled = photo.shot != null && state.phase == AppPhase.Ready && !state.plugBusy,
                            onClick = {
                                if (ready.size > 1) showConvertMenu = true
                                else state.startConvert(listOf(photo), photo)
                            }
                        ) {
                            Icon(if (photo.done) Icons.Default.Tune else Icons.Default.AutoAwesome, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text(if (photo.done) "Edit" else if (state.engineMode == ConversionEngine.BUILTIN) "Film Lab" else "Convert")
                        }
                        DropdownMenu(expanded = showConvertMenu, onDismissRequest = { showConvertMenu = false }) {
                            DropdownMenuItem(text = { Text("This Photo (${state.engineMode.label})") }, onClick = { showConvertMenu = false; state.startConvert(listOf(photo), photo) })
                            DropdownMenuItem(text = { Text("All ${ready.size} Photos") }, onClick = { showConvertMenu = false; state.startConvert(ready, photo) })
                            if (state.pluginReady) {
                                val other = if (state.engineMode == ConversionEngine.BUILTIN) ConversionEngine.PLUGIN else ConversionEngine.BUILTIN
                                DropdownMenuItem(text = { Text("Switch to ${other.label}") }, onClick = { showConvertMenu = false; state.setEngine(other) })
                            }
                        }
                    }
                }
            }
        }

        // Android 17 mandatory adaptive multi-window / landscape split layout!
        if (isWide) {
            Row(modifier = Modifier.fillMaxSize().padding(pad)) {
                canvasBlock(Modifier.weight(1f).fillMaxHeight())
                VerticalDivider(color = Color.White.copy(alpha = 0.1f))
                inspectorBlock(Modifier.width(340.dp).fillMaxHeight())
            }
        } else {
            Column(modifier = Modifier.fillMaxSize().padding(pad)) {
                val hasTallPanel = state.filmLabSession != null || state.activePanel != null || tool == EditorTool.CROP
                canvasBlock(Modifier.weight(if (hasTallPanel) 1f else 1f).fillMaxWidth())
                inspectorBlock(
                    if (state.filmLabSession != null || state.activePanel != null) Modifier.fillMaxWidth().fillMaxHeight(0.48f)
                    else Modifier.fillMaxWidth()
                )
            }
        }
    }

    if (savingVersion) {
        AlertDialog(
            onDismissRequest = { savingVersion = false },
            title = { Text("Save Version") },
            text = { OutlinedTextField(value = versionName, onValueChange = { versionName = it }, singleLine = true, label = { Text("Version name") }) },
            confirmButton = {
                Button(
                    enabled = versionName.isNotBlank(),
                    onClick = {
                        savingVersion = false
                        scope.launch {
                            runCatching { state.saveVersion(photo, versionName) }
                                .onSuccess { state.say("Saved version “$versionName”") }
                                .onFailure { state.say(it.message ?: "Save failed") }
                        }
                    }
                ) { Text("Save") }
            },
            dismissButton = { TextButton(onClick = { savingVersion = false }) { Text("Cancel") } }
        )
    }
}

@Composable
private fun CropOverlayView(
    cropL: Double, cropT: Double, cropR: Double, cropB: Double,
    grid: CropGrid,
    showFrame: Boolean,
    onChange: (Double, Double, Double, Double) -> Unit
) {
    var l by remember(cropL) { mutableDoubleStateOf(cropL) }
    var t by remember(cropT) { mutableDoubleStateOf(cropT) }
    var r by remember(cropR) { mutableDoubleStateOf(cropR) }
    var b by remember(cropB) { mutableDoubleStateOf(cropB) }
    var grip by remember { mutableIntStateOf(0) }

    Canvas(
        modifier = Modifier
            .fillMaxSize()
            .pointerInput(showFrame) {
                if (!showFrame) return@pointerInput
                detectDragGestures(
                    onDragStart = { start ->
                        val w = size.width.toFloat().coerceAtLeast(1f)
                        val h = size.height.toFloat().coerceAtLeast(1f)
                        val fx0 = l.toFloat() * w; val fx1 = r.toFloat() * w
                        val fy0 = t.toFloat() * h; val fy1 = b.toFloat() * h
                        val rad = 70f
                        var g = 0
                        if (kotlin.math.abs(start.x - fx0) < rad) g = g or 1
                        else if (kotlin.math.abs(start.x - fx1) < rad) g = g or 2
                        if (kotlin.math.abs(start.y - fy0) < rad) g = g or 4
                        else if (kotlin.math.abs(start.y - fy1) < rad) g = g or 8
                        grip = g
                    },
                    onDrag = { change, drag ->
                        change.consume()
                        val dx = drag.x / size.width.toDouble().coerceAtLeast(1.0)
                        val dy = drag.y / size.height.toDouble().coerceAtLeast(1.0)
                        val minSpan = 0.08
                        if (grip == 0) {
                            val cx = dx.coerceIn(-l, 1.0 - r)
                            val cy = dy.coerceIn(-t, 1.0 - b)
                            l += cx; r += cx; t += cy; b += cy
                        } else {
                            if ((grip and 1) != 0) l = (l + dx).coerceIn(0.0, r - minSpan)
                            if ((grip and 2) != 0) r = (r + dx).coerceIn(l + minSpan, 1.0)
                            if ((grip and 4) != 0) t = (t + dy).coerceIn(0.0, b - minSpan)
                            if ((grip and 8) != 0) b = (b + dy).coerceIn(t + minSpan, 1.0)
                        }
                        onChange(l, t, r, b)
                    }
                )
            }
    ) {
        val x0 = if (showFrame) (l * size.width).toFloat() else 0f
        val y0 = if (showFrame) (t * size.height).toFloat() else 0f
        val x1 = if (showFrame) (r * size.width).toFloat() else size.width
        val y1 = if (showFrame) (b * size.height).toFloat() else size.height
        val fw = max(1f, x1 - x0); val fh = max(1f, y1 - y0)

        if (showFrame) {
            val mask = Color.Black.copy(alpha = 0.55f)
            drawRect(mask, Offset(0f, 0f), Size(size.width, y0))
            drawRect(mask, Offset(0f, y1), Size(size.width, size.height - y1))
            drawRect(mask, Offset(0f, y0), Size(x0, fh))
            drawRect(mask, Offset(x1, y0), Size(size.width - x1, fh))
            drawRect(Color.White, Offset(x0, y0), Size(fw, fh), style = Stroke(width = 3f))
        }
        for (frac in grid.lines) {
            val gx = x0 + fw * frac
            val gy = y0 + fh * frac
            drawLine(Color.White.copy(alpha = 0.55f), Offset(gx, y0), Offset(gx, y1), strokeWidth = 1.5f)
            drawLine(Color.White.copy(alpha = 0.55f), Offset(x0, gy), Offset(x1, gy), strokeWidth = 1.5f)
        }
    }
}
