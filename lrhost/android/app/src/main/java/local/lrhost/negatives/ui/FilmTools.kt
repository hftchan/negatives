// The darkroom tools of Film Lab: histogram, curves, colour mixer, detail, and dodge and burn with handles on the photo.
// Same tools, names and ranges as native/app/FilmTools.swift; what they do is in native/c/tools.c.
package local.lrhost.negatives.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import local.lrhost.negatives.engine.FilmPrint
import local.lrhost.negatives.engine.Histogram
import local.lrhost.negatives.engine.PrintTools
import local.lrhost.negatives.engine.cropBox
import local.lrhost.negatives.gpu.DevelopRenderer
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

private val PLAIN = listOf(Color.Red, Color.Green, Color(0xFF4D7DFF), Color.White)
private val OWN_INK = listOf(Color(0.75f, 0.1f, 0.1f), Color(0.1f, 0.6f, 0.15f), Color(0.12f, 0.25f, 0.8f))
private val MIXER_INK = listOf(Color(0xFFE64240), Color(0xFFED8C33), Color(0xFFE6CC40), Color(0xFF54B854), Color(0xFF40BFBF), Color(0xFF407AEB), Color(0xFF8C5CE0), Color(0xFFE052AD))

/** Measured again whenever the photo changes. */
@Composable
private fun histogramOf(photo: PhotoModel, state: NegativesAppState): Histogram? {
    var h by remember(photo.id) { mutableStateOf<Histogram?>(null) }
    LaunchedEffect(photo.id, photo.version, photo.shot) {
        delay(40)
        val pic = photo.shot?.thumb ?: return@LaunchedEffect
        val plan = state.planFor(photo) ?: return@LaunchedEffect
        val b = cropBox(photo.settings)
        h = withContext(Dispatchers.Default) { Histogram.of(pic, plan, b) }
    }
    return h
}

private fun DrawScope.histogram(h: Histogram, only: Int?, strength: Float = 1f) {
    // the highest bar is often a single one at the end: scale to the rest
    val inside = ArrayList<Float>(1000)
    for (c in 0..3) for (i in 3 until 253) inside.add(h.bins[256 * c + i])
    inside.sort()
    val top = max(inside[inside.size * 995 / 1000], 1e-5f) * 1.15f
    fun line(c: Int) = Path().apply {
        moveTo(0f, size.height)
        for (i in 0..255) {
            val v = (h.bins[256 * c + max(0, i - 1)] + 2 * h.bins[256 * c + i] + h.bins[256 * c + min(255, i + 1)]) / 4
            lineTo(size.width * i / 255, size.height * (1 - min(1f, sqrt(v / top))))
        }
        lineTo(size.width, size.height); close()
    }
    if (only != null) drawPath(line(only), PLAIN[only].copy(alpha = 0.5f * strength))
    else for (c in 0..2) drawPath(line(c), OWN_INK[c], blendMode = BlendMode.Plus)
}

/** How often each brightness occurs in the photo as it will be printed. A tap marks on the photo what has no detail left. */
@Composable
internal fun HistogramView(photo: PhotoModel, state: NegativesAppState, bw: Boolean, modifier: Modifier = Modifier) {
    val h = histogramOf(photo, state)
    val low = h?.low ?: 0f; val high = h?.high ?: 0f
    val words = if (h == null) "Histogram. Not ready" else "Histogram. %.1f percent without shadow detail, %.1f percent without highlight detail".format(low * 100, high * 100)
    Canvas(
        modifier.fillMaxWidth().height(52.dp).clip(RoundedCornerShape(10.dp))
            .background(Color.White.copy(alpha = if (state.showClipping) 0.10f else 0.05f))
            .clickable(onClickLabel = "Mark lost detail on the photo") { state.showClipping = !state.showClipping }
            .semantics { contentDescription = words }
    ) {
        h?.let { histogram(it, if (bw) 3 else null) }
        // lit when more than one pixel in a thousand is lost
        val s = 8.dp.toPx(); val m = 6.dp.toPx()
        for ((x, lost, ink) in listOf(Triple(m, low, Color(0xFF4D7DFF)), Triple(size.width - m - s, high, Color.Red))) {
            val p = Path().apply { moveTo(x, m + s); lineTo(x + s / 2, m); lineTo(x + s, m + s); close() }
            if (lost > 0.001f) drawPath(p, ink) else drawPath(p, Color.Gray, style = Stroke(1.dp.toPx()))
        }
    }
}

/** Tap to add a point, drag to move it, drag it out of the frame to take it away. */
@Composable
internal fun CurveEditor(photo: PhotoModel, state: NegativesAppState, tools: PrintTools, bw: Boolean, change: ((PrintTools) -> PrintTools) -> Unit) {
    var which by remember { mutableStateOf(PrintTools.Curve.ALL) }
    var held by remember { mutableStateOf<Int?>(null) }
    var gone by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    if (bw && which != PrintTools.Curve.ALL) which = PrintTools.Curve.ALL
    val h = histogramOf(photo, state)
    val points = tools.curves[which.ordinal]
    val now by rememberUpdatedState(points)
    val send by rememberUpdatedState(change)
    val line = remember(tools.curves, which) { tools.line(which, 97) }
    val ink = listOf(Color.White, Color.Red, Color.Green, Color(0xFF4D7DFF))[which.ordinal]
    // one row, so that the whole curve stays in view on a phone
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        if (!bw) PrintTools.Curve.entries.forEachIndexed { i, c ->
            Box(Modifier.size(40.dp, 44.dp).selectable(which == c, role = Role.RadioButton) { which = c }.semantics { contentDescription = c.title }, contentAlignment = Alignment.Center) {
                Box(Modifier.size(28.dp).border(2.dp, if (which == c) Color.White else Color.Transparent, CircleShape).padding(5.dp).background(listOf(Color(0xFFC8C8C8), Color.Red, Color.Green, Color(0xFF4D7DFF))[i], CircleShape))
            }
        }
        Spacer(Modifier.weight(1f))
        Box {
            TextButton(onClick = { menu = true }) { Text("Start From") }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                for ((name, l) in listOf(
                    "More contrast" to listOf(0.0 to 0.0, 0.25 to 0.19, 0.75 to 0.81, 1.0 to 1.0), "Softer contrast" to listOf(0.0 to 0.0, 0.25 to 0.30, 0.75 to 0.70, 1.0 to 1.0),
                    "Faded blacks" to listOf(0.0 to 0.07, 0.2 to 0.21, 0.6 to 0.61, 1.0 to 1.0), "Slide film" to listOf(0.0 to 0.0, 0.18 to 0.10, 0.5 to 0.52, 0.8 to 0.90, 1.0 to 1.0)
                )) DropdownMenuItem(text = { Text(name) }, onClick = { menu = false; change { t -> t.with(which, l.map { PrintTools.Point(it.first, it.second) }) } })
            }
        }
        TextButton(onClick = { change { it.with(which, PrintTools.STRAIGHT) } }, enabled = points != PrintTools.STRAIGHT) { Text("Reset") }
    }
    Canvas(
        Modifier.fillMaxWidth().widthIn(max = 420.dp).height(172.dp).clip(RoundedCornerShape(10.dp)).background(Color.White.copy(alpha = 0.04f))
            .semantics { contentDescription = "${which.title} curve, ${points.size} points" }
            .pointerInput(which) {
                val near = 26.dp.toPx(); val out = 24.dp.toPx()
                fun put(l: List<PrintTools.Point>) = send { it.with(which, l) }
                awaitEachGesture {
                    val down = awaitFirstDown(); down.consume()
                    val w = size.width.toFloat(); val k = size.height.toFloat()
                    if (w <= 0 || k <= 0) return@awaitEachGesture
                    fun far(q: PrintTools.Point) = (Offset((q.x * w).toFloat(), ((1 - q.y) * k).toFloat()) - down.position).getDistance()
                    // the points as this gesture has them: what is stored follows a moment later
                    var l = now
                    val nearest = l.indices.minByOrNull { far(l[it]) }
                    var i = if (nearest != null && far(l[nearest]) < near) nearest else -1
                    if (i < 0) {
                        val x = (down.position.x / w).toDouble().coerceIn(0.0, 1.0); val y = (1 - down.position.y / k).toDouble().coerceIn(0.0, 1.0)
                        val at = l.indexOfFirst { it.x > x }.let { if (it < 0) l.size else it }
                        // no closer than a hair to its neighbours
                        if (l.size >= PrintTools.MOST_POINTS || (at > 0 && x - l[at - 1].x < 0.02) || (at < l.size && l[at].x - x < 0.02)) return@awaitEachGesture
                        l = l.take(at) + PrintTools.Point(x, y) + l.drop(at); i = at
                        put(l)
                    }
                    held = i; gone = false
                    val edge = i == 0 || i == l.size - 1
                    val low = if (i > 0) l[i - 1].x + 0.02 else 0.0; val high = if (i < l.size - 1) l[i + 1].x - 0.02 else 1.0
                    drag(down.id) { e ->
                        e.consume()
                        val p = e.position
                        gone = !edge && (p.x < -out || p.y < -out || p.x > w + out || p.y > k + out)
                        if (low <= high) {
                            val q = PrintTools.Point((p.x / w).toDouble().coerceIn(low, high), (1 - p.y / k).toDouble().coerceIn(0.0, 1.0))
                            if (q != l[i]) { l = l.mapIndexed { j, o -> if (j == i) q else o }; put(l) }
                        }
                    }
                    if (gone) put(l.filterIndexed { j, _ -> j != i })
                    held = null; gone = false
                }
            }
    ) {
        h?.let { histogram(it, if (which == PrintTools.Curve.ALL) 3 else which.ordinal - 1, 0.45f) }
        for (i in 1..3) {
            drawLine(Color.White.copy(alpha = 0.13f), Offset(size.width * i / 4, 0f), Offset(size.width * i / 4, size.height))
            drawLine(Color.White.copy(alpha = 0.13f), Offset(0f, size.height * i / 4), Offset(size.width, size.height * i / 4))
        }
        drawLine(Color.White.copy(alpha = 0.2f), Offset(0f, size.height), Offset(size.width, 0f), pathEffect = PathEffect.dashPathEffect(floatArrayOf(10f, 10f)))
        line?.let { l ->
            val p = Path()
            l.forEachIndexed { i, y -> val x = size.width * i / (l.size - 1); val v = size.height * (1 - y); if (i == 0) p.moveTo(x, v) else p.lineTo(x, v) }
            drawPath(p, ink, style = Stroke(2.dp.toPx()))
        }
        points.forEachIndexed { i, q ->
            val at = Offset((size.width * q.x).toFloat(), (size.height * (1 - q.y)).toFloat()); val r = (if (held == i) 10 else 6).dp.toPx()
            val a = if (gone && held == i) 0.25f else 1f
            drawCircle(Color.Black.copy(alpha = 0.6f * a), r + 1.dp.toPx(), at); drawCircle((if (held == i) FilmAmber else ink).copy(alpha = a), r, at)
        }
    }
    Note("Tap to add a point. Drag a point out of the frame to remove it. The All curve keeps the colours as they are.")
}

@Composable
private fun Note(text: String) = Text(text, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

@Composable
private fun Heading(text: String) = Text(text, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)

/** Eight colours, each with its own hue, saturation and brightness. */
@Composable
internal fun MixerView(tools: PrintTools, change: ((PrintTools) -> PrintTools) -> Unit) {
    var colour by remember { mutableIntStateOf(0) }
    val names = PrintTools.COLOURS
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
        Text("Colour Mixer", style = MaterialTheme.typography.bodyMedium)
        if (tools.mix[colour].any { it != 0.0 }) TextButton(onClick = { change { t -> (0..2).fold(t) { q, k -> q.withMix(colour, k, 0.0) } } }) { Text("Reset ${names[colour]}") }
    }
    Row(Modifier.fillMaxWidth()) {
        MIXER_INK.forEachIndexed { i, ink ->
            Box(Modifier.weight(1f).height(48.dp).clickable { colour = i }.semantics { contentDescription = names[i] }, contentAlignment = Alignment.Center) {
                Box(Modifier.size(32.dp).border(if (colour == i) 2.5.dp else 0.dp, if (colour == i) Color.White else Color.Transparent, CircleShape).padding(4.dp).background(ink, CircleShape))
                if (tools.mix[i].any { it != 0.0 }) Box(Modifier.align(Alignment.BottomCenter).size(5.dp).background(Color.White, CircleShape))
            }
        }
    }
    listOf("Hue", "Saturation", "Brightness").forEachIndexed { k, name ->
        LabSlider(name, tools.mix[colour][k] * 100, -100.0..100.0, 0.0,
            left = if (k == 0) "To ${names[(colour + 7) % 8].lowercase()}" else null, right = if (k == 0) "To ${names[(colour + 1) % 8].lowercase()}" else null) { v -> change { it.withMix(colour, k, v / 100) } }
    }
}

/** Sharpness, grain, and large-scale contrast. */
@Composable
internal fun DetailTab(print: FilmPrint, xtrans: Boolean, change: ((FilmPrint) -> FilmPrint) -> Unit) {
    val t = print.tools
    fun set(f: (PrintTools) -> PrintTools) = change { it.with(f(it.tools)) }
    Heading("Sharpness")
    LabSlider("Sharpen", t.sharp * 100, 0.0..100.0, 0.0) { v -> set { it.copy(sharp = v / 100) } }
    LabSlider("Radius", t.radius, 1.0..8.0, 3.0, " px", "Fine", "Wide") { v -> set { it.copy(radius = v) } }
    if (xtrans) LabSlider("Scan Detail", print.detail, 0.0..100.0, FilmPrint.USUAL_DETAIL, "%", "As scanned", "Sharpest film") { v -> change { it.withDetail(v) } }
    Note("Sharpen follows contours and leaves the grain between them alone. Scan Detail takes out the blur of the scanning lens. Zoom in to judge both.")
    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
    Heading("Grain")
    if (xtrans) {
        Row(Modifier.fillMaxWidth().toggleable(t.real > 0, role = Role.Switch) { on -> set { it.copy(real = if (on) 1.0 else 0.0) } }, verticalAlignment = Alignment.CenterVertically) {
            Text("True Grain", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
            Switch(checked = t.real > 0, onCheckedChange = null)
        }
        Note("The film holds finer grain than the scan shows: the scanning lens blurs it. True Grain sharpens the grain together with the picture, closer to what is on the film. Off, grain stays as soft as it was scanned.")
    }
    LabSlider("Even Grain", t.even * 100, 0.0..100.0, 0.0, "%", "As scanned", "Even") { v -> set { it.copy(even = v / 100) } }
    LabSlider("Grain", t.grain * 100, -100.0..100.0, 0.0, "", "Smoother", "Stronger") { v -> set { it.copy(grain = v / 100) } }
    Note("Thin, underexposed parts of a negative print up to five times grainier than the rest. Even Grain brings them back to what the film shows at a normal exposure. It adds nothing that is not in the scan.")
    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
    Heading("Presence")
    LabSlider("Clarity", t.clarity * 100, -100.0..100.0, 0.0, "", "Softer", "Clearer") { v -> set { it.copy(clarity = v / 100) } }
    LabSlider("Contrast Mask", t.mask * 100, -100.0..100.0, 0.0, "", "Deeper", "Open shadows") { v -> set { it.copy(mask = v / 100) } }
    Note("The contrast mask is the darkroom way to fit a bright sky and dark ground on one print: large areas move closer together, small detail keeps its contrast.")
    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
    LabSlider("Vignette", t.vignette * 100, -100.0..100.0, 0.0, "", "Darker", "Brighter") { v -> set { it.copy(vignette = v / 100) } }
    if (t.vignette != 0.0) LabSlider("Vignette Middle", t.middle * 100, 0.0..100.0, 50.0, "%", "Small", "Large") { v -> set { it.copy(middle = v / 100) } }
    OutlinedButton(onClick = { change { it.withDetail(FilmPrint.USUAL_DETAIL).let { q -> q.with(q.tools.copy(sharp = 0.0, radius = 3.0, grain = 0.0, even = 0.0, real = 0.0, clarity = 0.0, mask = 0.0, vignette = 0.0, middle = 0.5)) } } }) { Text("Reset Detail") }
}

/** Dodge and burn: more or less light on a part of the print. */
@Composable
internal fun LightsView(photo: PhotoModel, state: NegativesAppState, tools: PrintTools, bw: Boolean, change: ((PrintTools) -> PrintTools) -> Unit) {
    val full = tools.lights.size >= PrintTools.MOST_LIGHTS
    fun add(l: PrintTools.Light) { if (!full) { val at = tools.lights.size; change { it.copy(lights = it.lights + l) }; state.lightAt = at } }
    fun fresh(kind: PrintTools.Kind): PrintTools.Light {
        val c = photo.crop; val w = c[2] - c[0]; val h = c[3] - c[1]; val x = (c[0] + c[2]) / 2; val y = (c[1] + c[3]) / 2
        // a gradient comes from the top of the picture as it is seen
        if (kind == PrintTools.Kind.GRADIENT) {
            val d = listOf(0.0 to -1.0, -1.0 to 0.0, 0.0 to 1.0, 1.0 to 0.0)[photo.rot and 3]
            return PrintTools.Light(kind, x + d.first * w * 0.42, y + d.second * h * 0.42, x, y, exposure = -0.5)
        }
        val k = photo.shot?.let { it.w.toDouble() / max(1, it.h) } ?: 1.5
        val r = 0.22 * min(w, h / k * 1.2)
        return PrintTools.Light(kind, x, y, r, r * k, exposure = if (kind == PrintTools.Kind.ELLIPSE) 0.5 else -0.5)
    }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        for (k in PrintTools.Kind.entries) OutlinedButton(onClick = { add(fresh(k)) }, enabled = !full, modifier = Modifier.weight(1f), contentPadding = PaddingValues(horizontal = 6.dp)) { Text(k.title, maxLines = 1) }
    }
    if (tools.lights.isEmpty()) {
        Note("Dodge and burn as under an enlarger: a part of the print gets more or less light, and its colours stay true. Add a circle for a face, a gradient for a sky, or Around for everything but the subject.")
        return
    }
    val at = state.lightAt?.takeIf { it in tools.lights.indices }
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        tools.lights.forEachIndexed { i, l -> FilterChip(selected = at == i, onClick = { state.lightAt = if (at == i) null else i }, label = { Text("${l.kind.title} ${i + 1}") }) }
    }
    if (at == null) return
    val l = tools.lights[at]
    fun set(f: (PrintTools.Light) -> PrintTools.Light) = change { t -> t.lights.getOrNull(at)?.let { t.with(at, f(it)) } ?: t }
    LabSlider("Exposure", l.exposure * 100, -200.0..200.0, 0.0, "", "Darker", "Brighter") { v -> set { it.copy(exposure = v / 100) } }
    if (!bw) {
        LabSlider("Warmth", l.warmth * 100, -100.0..100.0, 0.0, "", "Blue", "Yellow") { v -> set { it.copy(warmth = v / 100) } }
        LabSlider("Tint", l.tint * 100, -100.0..100.0, 0.0, "", "Green", "Magenta") { v -> set { it.copy(tint = v / 100) } }
    }
    if (l.kind != PrintTools.Kind.GRADIENT) LabSlider("Soft Edge", l.feather * 100, 0.0..100.0, 60.0, "%") { v -> set { it.copy(feather = v / 100) } }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        OutlinedButton(onClick = { add(l.copy(x = min(0.95, l.x + 0.08), x2 = if (l.kind == PrintTools.Kind.GRADIENT) min(0.98, l.x2 + 0.08) else l.x2)) }, enabled = !full) { Text("Duplicate") }
        OutlinedButton(onClick = { state.lightAt = null; change { t -> t.copy(lights = t.lights.filterIndexed { i, _ -> i != at }) } }) { Text("Remove", color = MaterialTheme.colorScheme.error) }
    }
    Note("Drag the dots on the photo to move and size it.")
}

/** The dots on the photo that move and size the chosen light. Only the dots take touches: zooming and panning go on below them. */
@Composable
internal fun BoxScope.LightHandles(photo: PhotoModel, state: NegativesAppState, request: DevelopRenderer.DrawRequest) {
    val i = state.lightAt ?: return
    val l = FilmPrint.parse(photo.filmLab?.print)?.tools?.lights?.getOrNull(i) ?: return
    var view by remember { mutableStateOf(IntSize.Zero) }
    val req by rememberUpdatedState(request)
    val pw = photo.shot?.w ?: return; val ph = photo.shot?.h ?: return
    fun at(x: Double, y: Double): Offset? = DevelopRenderer.viewPoint(req, pw, ph, view.width, view.height, x, y)?.let { Offset(it.first, it.second) }
    val half = with(LocalDensity.current) { 24.dp.roundToPx() }

    @Composable
    fun dot(x: Double, y: Double, name: String, small: Boolean, f: (PrintTools.Light, Pair<Double, Double>) -> PrintTools.Light) {
        val p = at(x, y) ?: return
        val here by rememberUpdatedState(p)
        // What takes the touch stays where the finger came down while the dot moves: a target that moves along would measure the finger against itself
        var hold by remember { mutableStateOf<Offset?>(null) }
        val t = hold ?: p
        Box(
            Modifier.offset { IntOffset(t.x.roundToInt() - half, t.y.roundToInt() - half) }.size(48.dp).semantics { contentDescription = name }
                .pointerInput(photo.id, i, name) {
                    awaitEachGesture {
                        val down = awaitFirstDown(); down.consume()
                        val from = here; var last = down.position
                        hold = from
                        try {
                            while (true) {
                                val c = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                c.consume()
                                if (c.position != last) {
                                    last = c.position
                                    val q = DevelopRenderer.photoPlace(req, pw, ph, view.width, view.height, from.x + last.x - down.position.x, from.y + last.y - down.position.y)
                                    val r = photo.filmLab; val print = FilmPrint.parse(r?.print); val old = print?.tools?.lights?.getOrNull(i)
                                    if (q != null && r != null && print != null && old != null) state.updateFilmLab(photo, r.copy(print = print.with(print.tools.with(i, f(old, q))).text))
                                }
                                if (!c.pressed) break
                            }
                        } finally { hold = null }
                    }
                }
        )
        Box(Modifier.offset { IntOffset(p.x.roundToInt() - half, p.y.roundToInt() - half) }.size(48.dp), contentAlignment = Alignment.Center) {
            Box(Modifier.size(if (small) 16.dp else 22.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape).padding(1.dp).background(if (small) Color.White else FilmAmber, CircleShape))
        }
    }

    Box(Modifier.matchParentSize().clipToBounds().onSizeChanged { view = it }) {
        if (view.width == 0 || view.height == 0) return@Box
        Canvas(Modifier.matchParentSize()) {
            val p = Path()
            if (l.kind == PrintTools.Kind.GRADIENT) { val a = at(l.x, l.y); val b = at(l.x2, l.y2); if (a != null && b != null) { p.moveTo(a.x, a.y); p.lineTo(b.x, b.y) } }
            else for (k in 0..72) { val t = k / 36.0 * Math.PI; val q = at(l.x + l.x2 * cos(t), l.y + l.y2 * sin(t)) ?: continue; if (k == 0) p.moveTo(q.x, q.y) else p.lineTo(q.x, q.y) }
            drawPath(p, Color.Black.copy(alpha = 0.5f), style = Stroke(3.dp.toPx()))
            drawPath(p, Color.White, style = Stroke(1.5.dp.toPx(), pathEffect = if (l.kind == PrintTools.Kind.GRADIENT) null else PathEffect.dashPathEffect(floatArrayOf(6.dp.toPx(), 4.dp.toPx()))))
        }
        if (l.kind == PrintTools.Kind.GRADIENT) {
            dot(l.x2, l.y2, "No effect", true) { o, q -> o.copy(x2 = q.first, y2 = q.second) }
            dot(l.x, l.y, "Full strength", false) { o, q -> o.copy(x = q.first, y = q.second) }
        } else {
            dot(l.x + l.x2, l.y, "Width", true) { o, q -> o.copy(x2 = max(0.01, abs(q.first - o.x))) }
            dot(l.x, l.y + l.y2, "Height", true) { o, q -> o.copy(y2 = max(0.01, abs(q.second - o.y))) }
            dot(l.x, l.y, "Middle", false) { o, q -> o.copy(x = q.first, y = q.second) }
        }
    }
}
