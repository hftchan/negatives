package local.lrhost.negatives.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import local.lrhost.negatives.state.AppPhase
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import local.lrhost.negatives.state.RollModel
import kotlin.math.max

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RollScreen(
    roll: RollModel,
    state: NegativesAppState,
    onBack: () -> Unit,
    onEditPhoto: (PhotoModel) -> Unit,
    onPickFiles: (RollModel) -> Unit
) {
    var selecting by remember { mutableStateOf(false) }
    val picked = remember { mutableStateListOf<PhotoModel>() }
    val pickedGhosts = remember { mutableStateListOf<String>() }
    var showMore by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    var renameText by remember { mutableStateOf(roll.name) }
    var deleting by remember { mutableStateOf(false) }

    LaunchedEffect(roll.id, state.phase) {
        state.openRoll(roll)
    }

    val downloadableGhosts = roll.ghosts.filter { roll.cloud[it] == true }
    val totalSelected = picked.size + pickedGhosts.size
    val allSelectable = roll.photos.size + downloadableGhosts.size
    val chosenLocal = if (selecting) roll.photos.filter { picked.contains(it) } else roll.photos.toList()
    val isDownloadingThis = state.downloadingRolls[roll.id] == true
    val cannotConvert = chosenLocal.isEmpty() || state.phase != AppPhase.Ready || roll.coming > 0 || (!selecting && isDownloadingThis)

    fun leaveSelect() { selecting = false; picked.clear(); pickedGhosts.clear() }

    Scaffold(
        containerColor = Color.Black,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Black),
                title = {
                    Text(
                        if (selecting) (if (totalSelected == 0) "Select Photos" else "$totalSelected Selected") else roll.name,
                        maxLines = 1
                    )
                },
                navigationIcon = {
                    if (selecting) {
                        TextButton(onClick = {
                            if (totalSelected == allSelectable && allSelectable > 0) {
                                picked.clear(); pickedGhosts.clear()
                            } else {
                                picked.clear(); picked.addAll(roll.photos)
                                pickedGhosts.clear(); pickedGhosts.addAll(downloadableGhosts)
                            }
                        }) { Text(if (totalSelected == allSelectable && allSelectable > 0) "None" else "All") }
                    } else {
                        IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
                    }
                },
                actions = {
                    if (selecting) {
                        TextButton(onClick = { leaveSelect() }) { Text("Done", fontWeight = FontWeight.Bold) }
                    } else {
                        IconButton(onClick = { onPickFiles(roll) }) { Icon(Icons.Default.Add, "Add Photos") }
                        Box {
                            IconButton(onClick = { showMore = true }) { Icon(Icons.Default.MoreVert, "More") }
                            DropdownMenu(expanded = showMore, onDismissRequest = { showMore = false }) {
                                DropdownMenuItem(text = { Text("Select / Choose Photos") }, leadingIcon = { Icon(Icons.Default.CheckCircle, null) }, onClick = { showMore = false; selecting = true })
                                DropdownMenuItem(text = { Text("Rename Roll") }, leadingIcon = { Icon(Icons.Default.Edit, null) }, onClick = { showMore = false; renameText = roll.name; renaming = true })
                                DropdownMenuItem(text = { Text("Rotate All") }, leadingIcon = { Icon(Icons.Default.RotateRight, null) }, onClick = { showMore = false; state.rotatePhotos(roll.photos.toList()) })
                                if (state.canSync) {
                                    HorizontalDivider()
                                    DropdownMenuItem(text = { Text("Native Sensor & Dust Cal") }, leadingIcon = { Icon(Icons.Default.Memory, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "native") })
                                    DropdownMenuItem(text = { Text("Deep Review · Neon CLI") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "neon") })
                                    DropdownMenuItem(text = { Text("Deep Review · Astra") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "astra") })
                                    DropdownMenuItem(text = { Text("Deep Review · Opus") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "opus") })
                                    DropdownMenuItem(text = { Text("Check Analysis Status") }, leadingIcon = { Icon(Icons.Default.Info, null) }, onClick = { showMore = false; state.checkRollAnalysis(roll) })
                                    HorizontalDivider()
                                }
                                if (roll.photos.isNotEmpty() && roll.cloud.isNotEmpty()) {
                                    DropdownMenuItem(text = { Text("Remove Downloads Only") }, leadingIcon = { Icon(Icons.Default.CloudDone, null) }, onClick = { showMore = false; state.removeDownloadsOnly(roll) })
                                }
                                DropdownMenuItem(text = { Text("Delete Roll") }, leadingIcon = { Icon(Icons.Default.Delete, null) }, onClick = { showMore = false; deleting = true })
                            }
                        }
                    }
                }
            )
        },
        bottomBar = {
            Column(modifier = Modifier.fillMaxWidth().background(FilmSurface).navigationBarsPadding()) {
                DownloadBanner(state = state, excludingRollId = roll.id)
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 10.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    if (selecting && pickedGhosts.isNotEmpty() && picked.isEmpty()) {
                        val names = roll.ghosts.filter { pickedGhosts.contains(it) }
                        val sz = formatBytes(state.selectedBytes(roll, names))
                        Button(
                            onClick = { leaveSelect(); state.fetchSelected(roll, names) },
                            enabled = state.canSync,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Icon(Icons.Default.CloudDownload, null); Spacer(Modifier.width(8.dp))
                            Text("Download ${names.size} · $sz")
                        }
                    } else {
                        if (selecting && pickedGhosts.isNotEmpty()) {
                            val names = roll.ghosts.filter { pickedGhosts.contains(it) }
                            Button(onClick = { leaveSelect(); state.fetchSelected(roll, names) }, enabled = state.canSync) {
                                Text("Download (${names.size})")
                            }
                        }
                        Button(
                            onClick = {
                                val list = chosenLocal
                                leaveSelect()
                                list.firstOrNull()?.let { first ->
                                    onEditPhoto(first)
                                    state.startConvert(list, first)
                                }
                            },
                            enabled = !cannotConvert,
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(Icons.Default.AutoAwesome, null); Spacer(Modifier.width(6.dp))
                            Text(if (selecting) "Convert" else "Convert All", maxLines = 1)
                        }
                        if (selecting) {
                            OutlinedIconButton(onClick = { state.rotatePhotos(chosenLocal) }, enabled = picked.isNotEmpty()) {
                                Icon(Icons.Default.RotateRight, "Rotate")
                            }
                            OutlinedIconButton(onClick = { deleting = true }, enabled = picked.isNotEmpty()) {
                                Icon(Icons.Default.Delete, "Delete")
                            }
                        }
                        OutlinedButton(
                            onClick = { state.exportChoosing = chosenLocal; leaveSelect() },
                            enabled = chosenLocal.isNotEmpty() && roll.coming == 0
                        ) {
                            Icon(Icons.Default.Share, null)
                            if (!selecting) { Spacer(Modifier.width(6.dp)); Text("Export") }
                        }
                    }
                }
            }
        }
    ) { pad ->
        LazyVerticalGrid(
            columns = GridCells.Adaptive(minSize = 112.dp),
            horizontalArrangement = Arrangement.spacedBy(3.dp),
            verticalArrangement = Arrangement.spacedBy(3.dp),
            contentPadding = PaddingValues(bottom = 24.dp),
            modifier = Modifier.fillMaxSize().padding(pad)
        ) {
            items(roll.photos, key = { it.id }) { p ->
                val isOn = picked.contains(p)
                Box(
                    modifier = Modifier.aspectRatio(1f).clickable {
                        if (selecting) {
                            if (isOn) picked.remove(p) else picked.add(p)
                        } else onEditPhoto(p)
                    }
                ) {
                    PhotoThumbView(p)
                    if (selecting && isOn) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.35f)))
                    if (selecting) {
                        Icon(
                            imageVector = if (isOn) Icons.Default.CheckCircle else Icons.Default.RadioButtonUnchecked,
                            contentDescription = null,
                            tint = if (isOn) FilmAmber else Color.White,
                            modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp).size(22.dp)
                        )
                    } else if (p.done) {
                        Box(
                            modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp)
                                .size(18.dp).background(FilmAmber, CircleShape),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(Icons.Default.Check, null, tint = Color.Black, modifier = Modifier.size(12.dp))
                        }
                    }
                }
            }

            items(roll.ghosts, key = { "ghost:$it" }) { gName ->
                val isOn = pickedGhosts.contains(gName)
                val available = roll.cloud[gName] == true
                Box(
                    modifier = Modifier.aspectRatio(1f).clickable(enabled = available) {
                        if (selecting) {
                            if (isOn) pickedGhosts.remove(gName) else pickedGhosts.add(gName)
                        } else {
                            roll.openNext = gName
                            state.fetchOriginals(roll, first = gName)
                        }
                    }
                ) {
                    GhostThumbView(roll = roll, name = gName, badge = true, selected = if (selecting) isOn else null)
                }
            }

            item(span = { GridItemSpan(maxLineSpan) }) {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    if (isDownloadingThis) {
                        val total = max(1, if (roll.downloadBatchTotal > 0) roll.downloadBatchTotal else roll.totalCount)
                        val done = if (roll.downloadBatchTotal > 0) roll.downloadBatchDone.coerceAtMost(total) else roll.photos.size
                        Text("Downloading originals · $done of $total", style = MaterialTheme.typography.bodyMedium)
                        LinearProgressIndicator(
                            progress = { done.toFloat() / total.toFloat() },
                            color = FilmAmber,
                            modifier = Modifier.fillMaxWidth(0.8f)
                        )
                        Text(
                            "Runs in Android foreground service — safe to leave this screen or lock your phone.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            textAlign = TextAlign.Center
                        )
                        OutlinedButton(onClick = { state.pauseDownloads(roll) }) { Text("Pause") }
                    } else if (roll.ghosts.isNotEmpty()) {
                        val n = state.missingCloudNames(roll).size
                        if (n > 0) {
                            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                OutlinedButton(onClick = { selecting = true }, enabled = state.canSync) {
                                    Icon(Icons.Default.CheckCircle, null, modifier = Modifier.size(18.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text("Choose Photos")
                                }
                                OutlinedButton(onClick = { state.fetchOriginals(roll) }, enabled = state.canSync) {
                                    Icon(Icons.Default.CloudDownload, null, modifier = Modifier.size(18.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text("All $n · ${formatBytes(state.missingBytes(roll))}")
                                }
                            }
                            Text(
                                if (state.canSync) "Rough-positive contact sheet previews. Tap any frame to download & open, or Choose Photos to pick specific frames."
                                else "Turn off Offline Mode to download originals.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                textAlign = TextAlign.Center
                            )
                        }
                    }
                    if (roll.photos.isNotEmpty()) {
                        Text(
                            "${roll.photos.size} downloaded" + if (roll.doneCount > 0) ", ${roll.doneCount} converted" else "",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        }
    }

    if (renaming) {
        AlertDialog(
            onDismissRequest = { renaming = false },
            title = { Text("Rename Roll") },
            text = { OutlinedTextField(value = renameText, onValueChange = { renameText = it }, singleLine = true) },
            confirmButton = { Button(onClick = { state.renameRoll(roll, renameText); renaming = false }) { Text("Rename") } },
            dismissButton = { TextButton(onClick = { renaming = false }) { Text("Cancel") } }
        )
    }

    if (deleting) {
        AlertDialog(
            onDismissRequest = { deleting = false },
            title = { Text(if (selecting) "Delete ${picked.size} photo(s)?" else "Delete “${roll.name}”?") },
            text = { Text("Changes sync across all your devices. Mini PC keeps deleted originals in trash.") },
            confirmButton = {
                Button(
                    onClick = {
                        if (selecting) { chosenLocal.forEach(state::removePhotoEverywhere); leaveSelect() }
                        else { state.deleteRollEverywhere(roll); onBack() }
                        deleting = false
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)
                ) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { deleting = false }) { Text("Cancel") } }
        )
    }
}
