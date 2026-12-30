package local.lrhost.negatives.ui

import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import local.lrhost.negatives.engine.ColorSpaceMode
import local.lrhost.negatives.engine.ExportFormat
import local.lrhost.negatives.engine.ExportOptions
import local.lrhost.negatives.state.ExportDestination
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ExportSheetDialog(
    photos: List<PhotoModel>,
    state: NegativesAppState,
    onDismiss: () -> Unit,
    onChooseSafFolder: (ExportOptions) -> Unit,
    onShareUris: (List<Uri>) -> Unit
) {
    val ready = photos.filter { it.shot != null }
    var opts by remember { mutableStateOf(state.exportOptions) }
    val job = state.exportJob
    val sizes = listOf(0, 6000, 4096, 3000, 2048, 1200)

    ModalBottomSheet(
        onDismissRequest = { if (job == null || job.finished) { state.exportJob = null; onDismiss() } },
        containerColor = FilmSurface
    ) {
        if (job != null) {
            Column(
                modifier = Modifier.fillMaxWidth().padding(24.dp).navigationBarsPadding(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(16.dp)
            ) {
                if (job.finished) {
                    val good = job.done - job.failed.size
                    Icon(
                        if (job.failed.isEmpty()) Icons.Default.CheckCircle else Icons.Default.Warning,
                        null, tint = FilmAmber, modifier = Modifier.size(52.dp)
                    )
                    Text(
                        "$good photo${if (good == 1) "" else "s"} " +
                            when (job.destination) {
                                ExportDestination.GALLERY -> "saved to Gallery"
                                ExportDestination.FOLDER -> "saved to Folder"
                                ExportDestination.SHARE -> "ready to share"
                            },
                        style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold
                    )
                    Text(
                        "${formatBytes(job.totalBytes)} · ${job.options.format.id} · ${job.activeLanes} parallel lanes",
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    if (job.failed.isNotEmpty()) {
                        Text(job.failed.take(3).joinToString("\n"), color = MaterialTheme.colorScheme.error, textAlign = TextAlign.Center)
                    }
                    Button(
                        onClick = { state.exportJob = null; onDismiss() },
                        modifier = Modifier.fillMaxWidth()
                    ) { Text("Done") }
                } else {
                    Text(
                        if (job.photos.size == 1) "Developing at full quality…"
                        else "Exporting ${minOf(job.done + 1, job.photos.size)} of ${job.photos.size} (${job.activeLanes} lanes)",
                        style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold
                    )
                    LinearProgressIndicator(
                        progress = { job.done.toFloat() / job.photos.size.coerceAtLeast(1).toFloat() },
                        color = FilmAmber,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Text(
                        "Runs in Android foreground service — switch apps or lock screen safely.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    OutlinedButton(
                        onClick = { job.stopRequested = true },
                        enabled = !job.stopRequested,
                        modifier = Modifier.fillMaxWidth()
                    ) { Text(if (job.stopRequested) "Stopping…" else "Stop") }
                }
            }
        } else {
            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 18.dp).navigationBarsPadding(),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                Text(
                    if (photos.size == 1) "Export Photo" else "Export ${photos.size} Photos",
                    style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold
                )

                LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(ExportFormat.entries) { f ->
                        val selected = opts.format == f
                        Surface(
                            shape = RoundedCornerShape(14.dp),
                            color = if (selected) FilmAmber else FilmCard,
                            modifier = Modifier.clickable { opts = opts.copy(format = f) }
                        ) {
                            Column(
                                modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                                horizontalAlignment = Alignment.CenterHorizontally
                            ) {
                                Text(
                                    f.id,
                                    fontWeight = FontWeight.SemiBold,
                                    color = if (selected) Color.Black else Color.White
                                )
                                if (f.androidExclusive) {
                                    Text("HDR+", style = MaterialTheme.typography.labelSmall, color = if (selected) Color.Black.copy(alpha = 0.7f) else FilmAmber)
                                }
                            }
                        }
                    }
                }
                Text(opts.format.about, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

                if (opts.format == ExportFormat.DNG) {
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Keep plug-in edit as Lightroom mask", modifier = Modifier.weight(1f))
                        Switch(checked = opts.mask, onCheckedChange = { opts = opts.copy(mask = it) })
                    }
                } else {
                    if (opts.format == ExportFormat.JXL || opts.format == ExportFormat.WEBP) {
                        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                            Text("Lossless", modifier = Modifier.weight(1f))
                            Switch(checked = opts.lossless, onCheckedChange = { opts = opts.copy(lossless = it) })
                        }
                    }
                    if (opts.format.lossy && !opts.lossless) {
                        Column {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                Text("Quality")
                                Text("${(opts.quality * 100).roundToInt()}%", color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            Slider(value = opts.quality.toFloat(), onValueChange = { opts = opts.copy(quality = it.toDouble()) }, valueRange = 0.3f..1.0f)
                        }
                    }
                    if (opts.format == ExportFormat.TIFF) {
                        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                            Text("LZW lossless compression", modifier = Modifier.weight(1f))
                            Switch(checked = opts.compress, onCheckedChange = { opts = opts.copy(compress = it) })
                        }
                    }

                    Text("Extra sharpening · ${(opts.sharpen * 100).roundToInt()}%")
                    Slider(value = opts.sharpen.toFloat(), onValueChange = { opts = opts.copy(sharpen = it.toDouble()) }, steps = 3)
                    // Colour space
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Colour Space", modifier = Modifier.weight(1f))
                        var csOpen by remember { mutableStateOf(false) }
                        Box {
                            OutlinedButton(onClick = { csOpen = true }) { Text(opts.space.title) }
                            DropdownMenu(expanded = csOpen, onDismissRequest = { csOpen = false }) {
                                ColorSpaceMode.entries.forEach { sp ->
                                    DropdownMenuItem(text = { Text(sp.title) }, onClick = { csOpen = false; opts = opts.copy(space = sp) })
                                }
                            }
                        }
                    }

                    if (opts.format.depths.size > 1) {
                        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                            Text("Bit Depth", modifier = Modifier.weight(1f))
                            SingleChoiceSegmentedButtonRow {
                                opts.format.depths.forEachIndexed { i, b ->
                                    SegmentedButton(
                                        selected = opts.bits == b,
                                        onClick = { opts = opts.copy(depth = opts.depth + (opts.format.id to b)) },
                                        shape = SegmentedButtonDefaults.itemShape(i, opts.format.depths.size)
                                    ) { Text("$b-bit") }
                                }
                            }
                        }
                    }

                    // Size
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Size", modifier = Modifier.weight(1f))
                        var szOpen by remember { mutableStateOf(false) }
                        Box {
                            OutlinedButton(onClick = { szOpen = true }) { Text(if (opts.longEdge == 0) "Full Size" else "${opts.longEdge} px") }
                            DropdownMenu(expanded = szOpen, onDismissRequest = { szOpen = false }) {
                                sizes.forEach { s ->
                                    DropdownMenuItem(text = { Text(if (s == 0) "Full Size" else "$s px") }, onClick = { szOpen = false; opts = opts.copy(longEdge = s) })
                                }
                            }
                        }
                    }

                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Include camera EXIF data", modifier = Modifier.weight(1f))
                        Switch(checked = opts.facts, onCheckedChange = { opts = opts.copy(facts = it) })
                    }

                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.weight(1f)) {
                            Text("Clean up film scans")
                            Text("Default for Auto in Film Lab 2 → Repair on X-Trans scans. Explicit On or Off takes priority.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Switch(checked = opts.clean, onCheckedChange = { opts = opts.copy(clean = it) })
                    }
                }

                Button(
                    onClick = { state.startExport(ready, opts, ExportDestination.GALLERY) },
                    enabled = ready.isNotEmpty(),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Icon(Icons.Default.PhotoLibrary, null); Spacer(Modifier.width(8.dp))
                    Text("Save to Gallery (Pictures/Negatives)")
                }
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                    OutlinedButton(
                        onClick = { onChooseSafFolder(opts) },
                        enabled = ready.isNotEmpty(),
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Default.Folder, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp)); Text("USB / Folder")
                    }
                    OutlinedButton(
                        onClick = { state.startExport(ready, opts, ExportDestination.SHARE, onShareReady = onShareUris) },
                        enabled = ready.isNotEmpty(),
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Default.Share, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp)); Text("Share")
                    }
                }
                Spacer(Modifier.height(14.dp))
            }
        }
    }
}
