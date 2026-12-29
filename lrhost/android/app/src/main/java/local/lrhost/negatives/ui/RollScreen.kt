package local.lrhost.negatives.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import local.lrhost.negatives.state.*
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
    var deletingOne by remember { mutableStateOf<PhotoModel?>(null) }
    var show by remember { mutableStateOf(GridFilter.ALL) }
    var naming by remember { mutableStateOf<FilmPart?>(null) }
    var filmText by remember { mutableStateOf("") }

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
    fun convert(list: List<PhotoModel>) {
        val first = list.firstOrNull() ?: return
        onEditPhoto(first)
        state.startConvert(list, first)
    }
    fun mark(n: String): Mark = roll.here[n]?.mark ?: run { roll.turns; state.ghostMark(roll, n) }
    fun shown(l: List<String>) = if (show == GridFilter.ALL) l else l.filter { mark(it).touched == (show == GridFilter.EDITED) }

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
                                DropdownMenuItem(text = { Text("Turn All Upright") }, leadingIcon = { Icon(Icons.Default.AutoFixHigh, null) }, enabled = roll.photos.isNotEmpty(), onClick = { showMore = false; state.autoRotate(roll.photos.toList()) })
                                HorizontalDivider()
                                for (f in GridFilter.entries) {
                                    DropdownMenuItem(text = { Text(f.label) }, leadingIcon = { if (show == f) Icon(Icons.Default.Check, "Shown") }, onClick = { showMore = false; show = f })
                                }
                                if (state.canSync) {
                                    HorizontalDivider()
                                    DropdownMenuItem(text = { Text("Sensor Dust and Exposure") }, leadingIcon = { Icon(Icons.Default.Memory, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "native") })
                                    DropdownMenuItem(text = { Text("Ask Neon") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "neon") })
                                    DropdownMenuItem(text = { Text("Ask Astra") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "astra") })
                                    DropdownMenuItem(text = { Text("Ask Opus") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, onClick = { showMore = false; state.runRollAnalysis(roll, "opus") })
                                    DropdownMenuItem(text = { Text("Show Analysis") }, leadingIcon = { Icon(Icons.Default.Info, null) }, onClick = { showMore = false; state.showAnalysis(roll) })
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
                                convert(list)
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
            for (film in roll.films) {
                val names = shown(film.names)
                if (names.isEmpty()) continue
                if (roll.films.size > 1 || film.named) item(key = "film:${film.id}", span = { GridItemSpan(maxLineSpan) }) {
                    FilmHeader(
                        film = film,
                        canConvert = state.phase == AppPhase.Ready && roll.coming == 0 && film.names.any { roll.here.containsKey(it) },
                        first = film.id == roll.films.first().id,
                        onName = { filmText = if (film.named) film.title else ""; naming = film },
                        onConvert = { convert(film.names.mapNotNull { roll.here[it] }) },
                        onSelect = {
                            selecting = true
                            picked.clear(); picked.addAll(film.names.mapNotNull { roll.here[it] })
                            pickedGhosts.clear(); pickedGhosts.addAll(film.names.filter { !roll.here.containsKey(it) && roll.cloud[it] == true })
                        },
                        onJoin = { state.joinFilm(roll, film.id) }
                    )
                }
                items(names, key = { it }) { n ->
                    val p = roll.here[n]
                    if (p != null) {
                        val isOn = picked.contains(p)
                        PhotoCell(
                            photo = p,
                            selected = if (selecting) isOn else null,
                            ready = p.shot != null,
                            startsFilm = roll.films.any { it.id == n },
                            onTap = { if (!selecting) onEditPhoto(p) else if (isOn) picked.remove(p) else picked.add(p) },
                            onConvert = { convert(listOf(p)) },
                            onRotate = { state.rotatePhotos(listOf(p)) },
                            onUpright = { state.autoRotate(listOf(p)) },
                            onStartFilm = { state.startFilm(roll, n) },
                            onExport = { state.exportChoosing = listOf(p) },
                            onDelete = { deletingOne = p }
                        )
                    } else {
                        val isOn = pickedGhosts.contains(n)
                        val m = mark(n)
                        Box(
                            modifier = Modifier.aspectRatio(1f)
                                .semantics { contentDescription = n.substringBeforeLast('.') + ", not downloaded" + m.words }
                                .clickable(enabled = roll.cloud[n] == true) {
                                    if (selecting) {
                                        if (isOn) pickedGhosts.remove(n) else pickedGhosts.add(n)
                                    } else {
                                        roll.openNext = n
                                        state.fetchOriginals(roll, first = n)
                                    }
                                }
                        ) {
                            GhostThumbView(roll = roll, name = n, badge = true, selected = if (selecting) isOn else null, mark = m)
                        }
                    }
                }
            }

            if (show != GridFilter.ALL && roll.films.all { shown(it.names).isEmpty() }) item(key = "nothing", span = { GridItemSpan(maxLineSpan) }) {
                Text(
                    if (show == GridFilter.EDITED) "No Edited Photos" else "Every Photo Is Edited",
                    style = MaterialTheme.typography.titleMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 48.dp)
                )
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
                                if (state.canSync) "Automatic previews. Tap a photo to download and open it, or Choose Photos to pick some."
                                else "Turn off Offline Mode to download originals.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                textAlign = TextAlign.Center
                            )
                        }
                    }
                    if (roll.photos.isNotEmpty()) {
                        val untouched = roll.films.sumOf { f -> f.names.count { !mark(it).touched } }
                        Text(
                            if (roll.coming > 0) "Adding ${roll.coming}…"
                            else "${roll.photos.size} photo${if (roll.photos.size == 1) "" else "s"}" + (if (roll.ghosts.isNotEmpty()) " on this phone" else "") +
                                (if (roll.doneCount > 0) ", ${roll.doneCount} converted" else "") +
                                (if (untouched in 1 until roll.totalCount) ", $untouched not edited" else ""),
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

    naming?.let { film ->
        AlertDialog(
            onDismissRequest = { naming = null },
            title = { Text("Name This Film") },
            text = { OutlinedTextField(value = filmText, onValueChange = { filmText = it }, singleLine = true, supportingText = { Text("For example the film and where you used it.") }) },
            confirmButton = { Button(onClick = { state.nameFilm(roll, film.id, filmText); naming = null }) { Text("Save") } },
            dismissButton = { TextButton(onClick = { naming = null }) { Text("Cancel") } }
        )
    }

    deletingOne?.let { p ->
        AlertDialog(
            onDismissRequest = { deletingOne = null },
            title = { Text("Delete ${p.title}?") },
            text = { Text("Changes sync across all your devices. Mini PC keeps deleted originals in trash.") },
            confirmButton = {
                Button(
                    onClick = { deletingOne = null; val last = roll.totalCount <= 1; state.removePhotoEverywhere(p); if (last) onBack() },
                    colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)
                ) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { deletingOne = null }) { Text("Cancel") } }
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

/** One photo that is on this phone. Hold it for more. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PhotoCell(
    photo: PhotoModel, selected: Boolean?, ready: Boolean, startsFilm: Boolean,
    onTap: () -> Unit, onConvert: () -> Unit, onRotate: () -> Unit, onUpright: () -> Unit,
    onStartFilm: () -> Unit, onExport: () -> Unit, onDelete: () -> Unit
) {
    var menu by remember { mutableStateOf(false) }
    Box(
        modifier = Modifier.aspectRatio(1f)
            .semantics { contentDescription = photo.title + photo.mark.words }
            .combinedClickable(onClick = onTap, onLongClickLabel = "Options", onLongClick = { if (selected == null) menu = true })
    ) {
        PhotoThumbView(photo)
        if (selected == true) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.35f)))
        MarkBadge(photo.mark, Modifier.align(Alignment.BottomStart))
        if (selected != null) {
            Icon(
                imageVector = if (selected) Icons.Default.CheckCircle else Icons.Default.RadioButtonUnchecked,
                contentDescription = null,
                tint = if (selected) FilmAmber else Color.White,
                modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp).size(22.dp)
            )
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text("Convert") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, enabled = ready, onClick = { menu = false; onConvert() })
            DropdownMenuItem(text = { Text("Rotate") }, leadingIcon = { Icon(Icons.Default.RotateRight, null) }, onClick = { menu = false; onRotate() })
            DropdownMenuItem(text = { Text("Turn Upright") }, leadingIcon = { Icon(Icons.Default.AutoFixHigh, null) }, onClick = { menu = false; onUpright() })
            if (!startsFilm) DropdownMenuItem(text = { Text("A New Film Starts Here") }, leadingIcon = { Icon(Icons.Default.Movie, null) }, onClick = { menu = false; onStartFilm() })
            DropdownMenuItem(text = { Text("Export") }, leadingIcon = { Icon(Icons.Default.Share, null) }, enabled = ready, onClick = { menu = false; onExport() })
            HorizontalDivider()
            DropdownMenuItem(text = { Text("Delete") }, leadingIcon = { Icon(Icons.Default.Delete, null) }, onClick = { menu = false; onDelete() })
        }
    }
}

/** The line above each film of the roll. */
@Composable
private fun FilmHeader(
    film: FilmPart, canConvert: Boolean, first: Boolean,
    onName: () -> Unit, onConvert: () -> Unit, onSelect: () -> Unit, onJoin: () -> Unit
) {
    var menu by remember { mutableStateOf(false) }
    Row(modifier = Modifier.fillMaxWidth().padding(start = 12.dp, top = 14.dp, bottom = 2.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(modifier = Modifier.weight(1f).semantics(mergeDescendants = true) { heading() }) {
            Text(film.title, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(film.detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Box {
            IconButton(onClick = { menu = true }) { Icon(Icons.Default.MoreHoriz, "Options for ${film.title}") }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                DropdownMenuItem(text = { Text("Name This Film") }, leadingIcon = { Icon(Icons.Default.Edit, null) }, onClick = { menu = false; onName() })
                DropdownMenuItem(text = { Text("Convert This Film") }, leadingIcon = { Icon(Icons.Default.AutoAwesome, null) }, enabled = canConvert, onClick = { menu = false; onConvert() })
                DropdownMenuItem(text = { Text("Select These") }, leadingIcon = { Icon(Icons.Default.CheckCircle, null) }, onClick = { menu = false; onSelect() })
                if (!first) DropdownMenuItem(text = { Text("Join With the Film Before") }, leadingIcon = { Icon(Icons.Default.Merge, null) }, onClick = { menu = false; onJoin() })
            }
        }
    }
}
