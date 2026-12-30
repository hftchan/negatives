package local.lrhost.negatives.ui

import android.content.Intent
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import java.io.File
import java.text.DateFormat
import java.util.Date
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import local.lrhost.negatives.engine.SyncClient
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.RollModel
import org.json.JSONArray
import org.json.JSONObject

private fun JSONArray?.objects(): List<JSONObject> = if (this == null) emptyList() else (0 until length()).mapNotNull { optJSONObject(it) }
private fun JSONArray?.strings(): List<String> = if (this == null) emptyList() else (0 until length()).map { optString(it) }
private fun JSONArray?.numbers(): List<Double> = if (this == null) emptyList() else (0 until length()).map { optDouble(it, 0.0) }
private fun JSONObject.number(k: String): Double? = if (isNull(k)) null else optDouble(k).takeIf { it.isFinite() }
private fun short(n: String) = n.substringBeforeLast('.')
private fun percent(v: Double) = "${(100 * v).roundToInt()}%"

private const val HOW = "Every number comes from the raw files, measured on your own mini PC. No AI and no outside service.\n\nFocus: film grain covers the whole frame, so it shows whether a scan is sharp even where the photo itself is not. Its finest part is compared with its coarser part, with sensor noise taken off first, in nine places. Each scan is judged against its own roll, because every film has different grain.\n\nMovement: grain that is blurred in one direction only.\n\nExposure: densities above the clear edge of the film.\n\nScanned twice: the patterns of density match, also upside down or shifted."

/** What the mini PC measured in the raw files of an album (tools/roll_report.py). */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ReportScreen(roll: RollModel, state: NegativesAppState, onClose: () -> Unit) {
    var report by remember(roll.id) { mutableStateOf<JSONObject?>(null) }
    var note by remember(roll.id) { mutableStateOf("") }
    var now by remember(roll.id) { mutableStateOf<Pair<Int, Int>?>(null) }
    var how by remember { mutableStateOf(false) }
    val context = LocalContext.current
    val file = remember(roll.id) { File("${state.dataDir}/d/r/${roll.id}.json") }

    LaunchedEffect(roll.id, state.canSync) {
        if (report == null) report = withContext(Dispatchers.IO) { runCatching { JSONObject(file.readText()) }.getOrNull() }
        if (!state.canSync) { if (report == null) note = "Turn off Offline Mode and connect to the mini PC to measure this album."; return@LaunchedEffect }
        var missed = 0
        while (true) {
            val answer = runCatching { SyncClient.request("GET", "/sync/report?id=" + local.lrhost.negatives.engine.urlEnc(roll.id)) }.getOrNull()
            val got = answer?.takeIf { it.first in listOf(200, 202, 404, 500) }?.let { runCatching { JSONObject(String(it.second, Charsets.UTF_8)) }.getOrNull() }
            if (got == null) {
                if (++missed > 1) {
                    now = null
                    note = if (answer?.first == 404) "This mini PC does not make reports yet." else "The mini PC can’t be reached. Trying again." + if (report == null) "" else " This is the last report."
                }
                delay(4000)
                continue
            }
            missed = 0
            val running = got.optBoolean("running")
            note = got.optString("error").let { if (it.isEmpty()) "" else "The mini PC could not finish the report. $it" }
            if (got.has("headline")) {
                report = got
                if (!running) withContext(Dispatchers.IO) { runCatching { file.parentFile?.mkdirs(); val t = File(file.path + ".tmp"); t.writeText(got.toString()); t.renameTo(file) } }
            }
            now = if (running) Pair(got.optInt("done"), got.optInt("of")) else null
            if (!running) break
            delay(2500)
        }
    }
    fun open(n: String) {
        val p = roll.here[n]
        if (p == null && roll.cloud[n] != true) return
        onClose()
        if (p != null) state.currentPhoto = p else { roll.openNext = n; state.fetchOriginals(roll, first = n) }
    }

    Scaffold(
        containerColor = Color.Black,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Black),
                title = { Text("Roll Report") },
                navigationIcon = { IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                actions = {
                    val text = report?.optString("summary").orEmpty()
                    if (text.isNotEmpty()) IconButton(onClick = {
                        context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, roll.name + "\n\n" + text), null))
                    }) { Icon(Icons.Default.Share, "Share") }
                }
            )
        }
    ) { pad ->
        LazyColumn(Modifier.fillMaxSize().padding(pad), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            now?.let { (done, of) ->
                item(key = "now") {
                    Box2 {
                        Text(if (of > 0) "Measuring photo ${minOf(done + 1, of)} of $of" else "Waiting for its turn on the mini PC")
                        if (of > 0) LinearProgressIndicator(progress = { done.toFloat() / of }, color = FilmAmber, modifier = Modifier.fillMaxWidth())
                        else LinearProgressIndicator(color = FilmAmber, modifier = Modifier.fillMaxWidth())
                        Small("You can close this. The mini PC goes on by itself.")
                    }
                }
            }
            if (note.isNotEmpty()) item(key = "note") { Text(note, color = FilmAmber, style = MaterialTheme.typography.bodySmall) }
            val r = report
            if (r != null) {
                item(key = "head") {
                    Text(r.optString("headline"), style = MaterialTheme.typography.titleMedium)
                    r.number("updatedAt")?.let { Small("Measured " + DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(it.toLong()))) }
                }
                val todo = r.optJSONArray("todo").objects()
                val setup = r.optJSONArray("setup").objects()
                if (todo.isNotEmpty()) item(key = "t1") { Header("Photos") }
                items(todo, key = { "p" + it.optString("kind") }) { Finding(it, roll, ::open) }
                if (setup.isNotEmpty()) item(key = "t2") { Header("Your Scanning Set-up") }
                items(setup, key = { "s" + it.optString("kind") }) { Finding(it, roll, ::open) }
                val map = r.optJSONArray("map").numbers()
                if (map.size == 9) item(key = "map") {
                    Header("Sharpness Across the Camera Picture")
                    Sharpness(map)
                    Small("How much of the finest film grain each part keeps, compared with the sharpest part.")
                }
                val dust = r.optJSONObject("dust")
                if (dust != null && dust.optInt("w") > 0 && dust.optInt("h") > 0) item(key = "dust") {
                    val n = dust.optInt("spots")
                    val at = dust.optJSONArray("at").let { a -> if (a == null) emptyList() else (0 until a.length()).map { a.optJSONArray(it).numbers() }.filter { it.size >= 3 } }
                    Header("Dust on the Camera Sensor")
                    Text(if (n == 0) "Clean" else "$n spot${if (n == 1) "" else "s"}", Modifier.padding(bottom = 6.dp))
                    if (at.isNotEmpty()) Canvas(Modifier.fillMaxWidth().aspectRatio(dust.optInt("w").toFloat() / dust.optInt("h")).background(FilmCard, RoundedCornerShape(8.dp))) {
                        for (s in at) drawCircle(FilmAmber, radius = (3 + s[2].coerceIn(0.0, 6.0) * .8).dp.toPx(), style = Stroke(1.5.dp.toPx()),
                            center = Offset((s[0] / dust.optInt("w")).toFloat() * size.width, (s[1] / dust.optInt("h")).toFloat() * size.height))
                    }
                    Small(if (n == 0) "No spot returns in every photo." else "These spots are in the same place in every photo, so they are on the sensor. They are taken out of your photos by themselves. Cleaning the sensor removes them for good.")
                }
                val films = r.optJSONArray("rolls").objects()
                if (films.isNotEmpty()) item(key = "t3") { Header("Rolls") }
                items(films, key = { "f" + it.optInt("n") }) { f ->
                    Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}) {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text("Roll ${f.optInt("n")}", fontWeight = FontWeight.SemiBold)
                            Small("${short(f.optString("first"))} to ${short(f.optString("last"))}")
                        }
                        Small(facts(f))
                    }
                }
                if (films.isNotEmpty()) item(key = "t4") { Small("Light: how many stops more light the scan could take. Grain: compared with the usual roll in this album.") }
                item(key = "how") {
                    TextButton(onClick = { how = !how }) { Text(if (how) "Hide How This Is Measured" else "How This Is Measured") }
                    if (how) Small(HOW)
                }
            }
        }
    }
}

private fun facts(f: JSONObject): String {
    val n = f.optInt("photos")
    val l = mutableListOf("$n photo${if (n == 1) "" else "s"}")
    f.number("sharp")?.let { l += percent(it) + " sharp" }
    f.number("light")?.let { l += if (it >= .5) "%.1f stops more light".format(it) else if (it < 0) "%.1f stops less light".format(-it) else "light is right" }
    f.number("grain")?.let { l += if (abs(it - 1) < .03) "usual grain" else "grain ${abs(100 * it - 100).roundToInt()}% ${if (it > 1) "coarser" else "finer"}" }
    return l.joinToString(" · ")
}

@Composable private fun Header(t: String) = Text(t, style = MaterialTheme.typography.titleSmall, color = FilmAmber, modifier = Modifier.padding(top = 10.dp, bottom = 4.dp))
@Composable private fun Small(t: String) = Text(t, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
@Composable private fun Box2(content: @Composable ColumnScope.() -> Unit) =
    Column(Modifier.fillMaxWidth().background(FilmCard, RoundedCornerShape(12.dp)).padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp), content = content)

@Composable
private fun Finding(i: JSONObject, roll: RollModel, open: (String) -> Unit) = Box2 {
    Text(i.optString("title"), fontWeight = FontWeight.SemiBold)
    Small(i.optString("text"))
    val names = i.optJSONArray("photos").strings()
    if (names.isNotEmpty()) LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        items(names, key = { it }) { n ->
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                val p = roll.here[n]
                Box(Modifier.size(84.dp).clip(RoundedCornerShape(8.dp)).semantics { contentDescription = short(n) }.clickable(enabled = p != null || roll.cloud[n] == true) { open(n) }) {
                    if (p != null) PhotoThumbView(p) else GhostThumbView(roll, n, badge = true)
                }
                Text(short(n), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
private fun Sharpness(v: List<Double>) {
    val where = listOf("top left", "top", "top right", "left", "middle", "right", "bottom left", "bottom", "bottom right")
    Column(
        Modifier.fillMaxWidth().padding(bottom = 6.dp).clip(RoundedCornerShape(8.dp)).clearAndSetSemantics { contentDescription = where.zip(v) { a, b -> "$a ${percent(b)}" }.joinToString() },
        verticalArrangement = Arrangement.spacedBy(2.dp)
    ) {
        for (y in 0..2) Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
            for (x in 0..2) {
                val k = v[y * 3 + x]
                Box(Modifier.weight(1f).height(44.dp).background(FilmAmber.copy(alpha = ((k - .4) / .6).coerceIn(.12, 1.0).toFloat())), contentAlignment = Alignment.Center) {
                    Text(percent(k), color = if (k > .7) Color.Black else Color.White, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center)
                }
            }
        }
    }
}

/** Said where it matters: what you see may be old, why, and what to do. */
@Composable
fun LostBanner(state: NegativesAppState) {
    val t = state.lost ?: return
    if (state.offlineMode) return
    Column(Modifier.fillMaxWidth().background(FilmSurface).padding(horizontal = 16.dp, vertical = 8.dp)) {
        Text(t, style = MaterialTheme.typography.bodySmall, color = FilmAmber)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            TextButton(onClick = { state.syncNow(verbose = true) }, enabled = !state.syncingRolls) { Text(if (state.syncingRolls) "Trying…" else "Try Again") }
            TextButton(onClick = { state.showSettings = true }) { Text("Address") }
        }
    }
}
