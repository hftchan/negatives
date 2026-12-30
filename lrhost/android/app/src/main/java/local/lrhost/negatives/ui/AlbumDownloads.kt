package local.lrhost.negatives.ui

import android.content.Context
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import local.lrhost.negatives.engine.FilmPrint
import local.lrhost.negatives.state.*

@Composable
internal fun AlbumDownloads(r: RollModel, state: NegativesAppState, drafting: Boolean, toggle: () -> Unit, choose: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val cached = r.ghosts.count { r.previews[it] != null }
    val busy = state.downloadingRolls[r.id] == true
    Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
            Box {
                TextButton(onClick = { menu = true }) { Text(if (state.wifiOnly) "Wi-Fi only ▾" else "Wi-Fi + mobile data ▾") }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    for (wifi in listOf(true, false)) DropdownMenuItem(
                        text = { Text(if (wifi) "Wi-Fi only" else "Wi-Fi + mobile data") },
                        onClick = { menu = false; state.networkChoice(wifi, r) },
                        enabled = state.downloadingRolls.isEmpty() && !r.loadingPreviews)
                    if (state.downloadingRolls.isNotEmpty()) Text("Pause downloads to change network.", Modifier.padding(12.dp))
                    DropdownMenuItem(text = { Text("Download thumbnails") }, enabled = state.canSync && !r.loadingPreviews,
                        onClick = { menu = false; state.requestThumbnails(r) })
                }
            }
            TextButton(onClick = { if (!drafting && cached < r.ghosts.size) state.requestThumbnails(r); toggle() }) {
                Text(if (drafting) "Done drafting" else "Edit previews")
            }
        }
        if (busy) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (r.waitingWifi) "Waiting for Wi-Fi" else "Originals · ${r.downloadBatchDone} of ${r.downloadBatchTotal}", Modifier.weight(1f))
                TextButton(onClick = { state.pauseDownloads(r) }) { Text("Pause") }
            }
            LinearProgressIndicator(progress = { r.progress }, color = FilmAmber, modifier = Modifier.fillMaxWidth())
        } else if (!drafting && state.missingCloudNames(r).isNotEmpty()) {
            if (r.heldDownloads.isNotEmpty()) TextButton(onClick = { state.fetchSelected(r, r.heldDownloads) }, enabled = state.canSync) {
                Text("Resume · ${r.heldDownloads.size} photos")
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                TextButton(onClick = choose, enabled = state.canSync) { Text("Choose Photos") }
                OutlinedButton(onClick = { state.fetchOriginals(r) }, enabled = state.canSync) {
                    Text("Download All · ${formatBytes(state.missingBytes(r))}")
                }
            }
        }
        if (r.loadingPreviews) {
            Text("Thumbnails · $cached of ${r.ghosts.size}", style = MaterialTheme.typography.labelSmall)
            LinearProgressIndicator(progress = { cached.toFloat()/r.ghosts.size.coerceAtLeast(1) }, modifier = Modifier.fillMaxWidth())
        } else if (drafting) Text("Tap a thumbnail to draft without downloading the RAW.", style = MaterialTheme.typography.bodySmall)
        else if (!state.canSync) Text("Turn off Offline Mode to download photos.")
        else if (r.previewNotice.isNotBlank()) Text(r.previewNotice, style = MaterialTheme.typography.labelSmall)
    }
}

private fun drafts(c: Context) = c.getSharedPreferences("preview-drafts", Context.MODE_PRIVATE)
private fun readDraft(c: Context, key: String) = drafts(c).getString(key, null)?.split(",")
    ?.mapNotNull { it.toFloatOrNull()?.takeIf { x -> x.isFinite() } }?.takeIf { it.size == 4 }

@Composable
internal fun DraftButton(id: String, used: () -> Unit, change: ((FilmPrint) -> FilmPrint) -> Unit) {
    val context = LocalContext.current
    val v = remember(id) { readDraft(context, id) } ?: return
    var applied by remember(id) { mutableStateOf(false) }
    OutlinedButton(enabled = !applied, onClick = {
        change { print ->
            var result = print
            val sliders = listOf(FilmPrint.Slider.EXPOSURE, FilmPrint.Slider.CONTRAST, FilmPrint.Slider.WARMTH, FilmPrint.Slider.SATURATION)
            for ((i, slider) in sliders.withIndex()) {
                if (i == 3 && print.bw) continue
                val limit = if (i == 0) 2.0 else 1.0
                result = result.with(slider, (print[slider] + v[i]).coerceIn(-limit, limit))
            }
            result
        }
        applied = true
        used()
    }) { Text(if (applied) "Draft applied" else "Use preview draft") }
}

@Composable
internal fun DraftEditor(r: RollModel, name: String, state: NegativesAppState, close: () -> Unit) {
    val key = "${r.id}/$name"
    val context = LocalContext.current
    val v = remember(key) { (readDraft(context, key) ?: List(4) { 0f }).toMutableStateList() }
    val preview = r.previews[name]
    val bm = rememberPicture(preview?.jpg)
    fun save(download: Boolean) {
        drafts(context).edit().putString(key, v.joinToString(",")).apply()
        if (download && name in r.ghosts) state.fetchOriginals(r, name)
        close()
    }
    Dialog(onDismissRequest = close) {
        Surface(shape = MaterialTheme.shapes.large) {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(14.dp)) {
                Text(name, style = MaterialTheme.typography.titleMedium)
                if (bm == null) {
                    Text("Preview unavailable. Connect to the mini PC to download thumbnails.")
                    TextButton(onClick = { state.requestThumbnails(r) }, enabled = state.canSync && !r.loadingPreviews) { Text("Retry") }
                } else {
                    val matrix = ColorMatrix().apply {
                        setToSaturation(1f + v[3])
                        for (row in 0..2) {
                            val warmth = when(row) { 0 -> minOf(v[2], 0f); 2 -> -maxOf(v[2], 0f); else -> 0f }
                            for (col in 0..2) this[row,col] = this[row,col] * (1f + v[1]) * (1f + warmth*.4f)
                            this[row,4] = 46f*v[0] - 128f*v[1]
                        }
                    }
                    val rotation = ((r.saved[name]?.rot ?: 0) - (preview?.rot ?: 0)) * 90f
                    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                        Image(bitmap = bm.asImageBitmap(), contentDescription = name, colorFilter = ColorFilter.colorMatrix(matrix),
                            modifier = Modifier.size(218.dp).rotate(rotation))
                    }
                    Text("Approximate preview. Saved locally. Choose Use preview draft in Film Lab 2 to review on the RAW.", style = MaterialTheme.typography.bodySmall)
                    for ((i, title) in listOf("Exposure", "Contrast", "Warmth", "Saturation").withIndex()) {
                        val limit = if (i == 0) 1f else .5f
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(title, Modifier.width(82.dp), style = MaterialTheme.typography.bodySmall)
                            Slider(value = v[i], onValueChange = { v[i] = it }, valueRange = -limit..limit, modifier = Modifier.weight(1f))
                            Text("%.2f".format(v[i]), style = MaterialTheme.typography.labelSmall)
                        }
                    }
                    if (name in r.ghosts) OutlinedButton(onClick = { save(true) }, enabled = state.canSync) { Text("Save & download RAW") }
                }
                Row {
                    TextButton(onClick = close) { Text("Cancel") }
                    TextButton(onClick = { for (i in v.indices) v[i] = 0f }) { Text("Reset") }
                    TextButton(onClick = { save(false) }, enabled = bm != null) { Text("Save draft") }
                }
            }
        }
    }
}
