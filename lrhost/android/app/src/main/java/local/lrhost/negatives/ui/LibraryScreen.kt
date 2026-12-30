package local.lrhost.negatives.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import local.lrhost.negatives.engine.ConversionEngine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import local.lrhost.negatives.state.AppPhase
import local.lrhost.negatives.state.Mark
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PhotoModel
import local.lrhost.negatives.state.RollModel
import kotlin.math.max

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LibraryScreen(
    state: NegativesAppState,
    onOpenRoll: (RollModel) -> Unit,
    onPickPhotos: (RollModel?) -> Unit,
    onPickFiles: (RollModel?) -> Unit,
    onPickUsbFolder: () -> Unit
) {
    var showAddMenu by remember { mutableStateOf(false) }
    var renamingRoll by remember { mutableStateOf<RollModel?>(null) }
    var renameText by remember { mutableStateOf("") }
    var deletingRoll by remember { mutableStateOf<RollModel?>(null) }
    var contextRoll by remember { mutableStateOf<RollModel?>(null) }

    Scaffold(
        containerColor = Color.Black,
        topBar = {
            TopAppBar(
                title = { Text("Rolls", fontWeight = FontWeight.Bold) },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Black),
                navigationIcon = {
                    IconButton(onClick = { state.showSettings = true }) {
                        Icon(Icons.Default.Settings, contentDescription = "Settings")
                    }
                },
                actions = {
                    if (state.canSync) {
                        IconButton(onClick = { state.syncNow(verbose = true) }, enabled = !state.syncingRolls) {
                            if (state.syncingRolls) {
                                CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                            } else {
                                Icon(Icons.Default.Sync, contentDescription = "Sync")
                            }
                        }
                    }
                    Box {
                        IconButton(onClick = { showAddMenu = true }) {
                            Icon(Icons.Default.Add, contentDescription = "Import")
                        }
                        DropdownMenu(expanded = showAddMenu, onDismissRequest = { showAddMenu = false }) {
                            DropdownMenuItem(
                                text = { Text("Photo Library") },
                                leadingIcon = { Icon(Icons.Default.PhotoLibrary, null) },
                                onClick = { showAddMenu = false; onPickPhotos(null) }
                            )
                            DropdownMenuItem(
                                text = { Text("RAW Files") },
                                leadingIcon = { Icon(Icons.Default.FolderOpen, null) },
                                onClick = { showAddMenu = false; onPickFiles(null) }
                            )
                            DropdownMenuItem(
                                text = { Text("USB-C / SD Card Folder") },
                                leadingIcon = { Icon(Icons.Default.Usb, null) },
                                onClick = { showAddMenu = false; onPickUsbFolder() }
                            )
                        }
                    }
                }
            )
        },
        bottomBar = {
            Column(
                modifier = Modifier.fillMaxWidth().navigationBarsPadding().padding(bottom = 8.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                DownloadBanner(state = state, excludingRollId = null)
                if (state.lost != null) LostBanner(state)
                else state.syncIssue?.let { issue ->
                    Text(issue, color = FilmAmber, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(horizontal = 16.dp))
                }
                StartStatusBar(state)
            }
        }
    ) { pad ->
        Box(modifier = Modifier.fillMaxSize().padding(pad)) {
            when {
                state.phase == AppPhase.Address && state.rolls.isEmpty() -> AddressOnboarding(state)
                state.rolls.isEmpty() -> EmptyLibrary(
                    onPickFiles = { onPickFiles(null) },
                    onPickUsbFolder = onPickUsbFolder
                )
                else -> {
                    LazyVerticalGrid(
                        columns = GridCells.Adaptive(minSize = 165.dp),
                        contentPadding = PaddingValues(16.dp),
                        horizontalArrangement = Arrangement.spacedBy(16.dp),
                        verticalArrangement = Arrangement.spacedBy(20.dp),
                        modifier = Modifier.fillMaxSize()
                    ) {
                        items(state.rolls, key = { it.id }) { roll ->
                            RollCard(
                                roll = roll,
                                onClick = { onOpenRoll(roll) },
                                onLongClick = { contextRoll = roll }
                            )
                        }
                    }
                }
            }
        }
    }

    contextRoll?.let { r ->
        AlertDialog(
            onDismissRequest = { contextRoll = null },
            title = { Text(r.name) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(onClick = { contextRoll = null; renameText = r.name; renamingRoll = r }) {
                        Icon(Icons.Default.Edit, null); Spacer(Modifier.width(8.dp)); Text("Rename")
                    }
                    if (r.photos.isNotEmpty()) {
                        TextButton(onClick = { contextRoll = null; state.openRoll(r); state.exportChoosing = r.photos.toList() }) {
                            Icon(Icons.Default.Share, null); Spacer(Modifier.width(8.dp)); Text("Export Roll…")
                        }
                    }
                    if (r.photos.isNotEmpty() && r.cloud.isNotEmpty()) {
                        TextButton(onClick = { contextRoll = null; state.removeDownloadsOnly(r) }) {
                            Icon(Icons.Default.CloudDone, null); Spacer(Modifier.width(8.dp)); Text("Remove Downloads Only")
                        }
                    }
                    TextButton(
                        onClick = { contextRoll = null; deletingRoll = r },
                        colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)
                    ) {
                        Icon(Icons.Default.Delete, null); Spacer(Modifier.width(8.dp)); Text("Delete Roll")
                    }
                }
            },
            confirmButton = { TextButton(onClick = { contextRoll = null }) { Text("Close") } }
        )
    }

    renamingRoll?.let { r ->
        AlertDialog(
            onDismissRequest = { renamingRoll = null },
            title = { Text("Rename Roll") },
            text = { OutlinedTextField(value = renameText, onValueChange = { renameText = it }, singleLine = true, label = { Text("Roll name") }) },
            confirmButton = {
                Button(onClick = { state.renameRoll(r, renameText); renamingRoll = null }) { Text("Rename") }
            },
            dismissButton = { TextButton(onClick = { renamingRoll = null }) { Text("Cancel") } }
        )
    }

    deletingRoll?.let { r ->
        AlertDialog(
            onDismissRequest = { deletingRoll = null },
            title = { Text("Delete “${r.name}”?") },
            text = { Text("Deleting removes the roll on all synced devices (the Mini PC keeps originals in its trash folder). Removing downloads only frees space on this Pixel.") },
            confirmButton = {
                Button(
                    onClick = { state.deleteRollEverywhere(r); deletingRoll = null },
                    colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)
                ) { Text("Delete Roll") }
            },
            dismissButton = {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (r.photos.isNotEmpty() && r.cloud.isNotEmpty()) {
                        TextButton(onClick = { state.removeDownloadsOnly(r); deletingRoll = null }) { Text("Free Space Only") }
                    }
                    TextButton(onClick = { deletingRoll = null }) { Text("Cancel") }
                }
            }
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun RollCard(roll: RollModel, onClick: () -> Unit, onLongClick: () -> Unit) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .combinedClickable(onClick = onClick, onLongClick = onLongClick),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(1f)
                .clip(RoundedCornerShape(18.dp))
                .background(FilmCard)
                .border(1.dp, Color.White.copy(alpha = 0.08f), RoundedCornerShape(18.dp))
        ) {
            val p = roll.photos.take(4)
            val total = minOf(4, roll.totalCount)
            if (total == 4) {
                Column(verticalArrangement = Arrangement.spacedBy(2.dp), modifier = Modifier.fillMaxSize()) {
                    for (y in 0..1) {
                        Row(horizontalArrangement = Arrangement.spacedBy(2.dp), modifier = Modifier.weight(1f).fillMaxWidth()) {
                            for (x in 0..1) {
                                Box(modifier = Modifier.weight(1f).fillMaxHeight()) {
                                    MosaicTile(roll, p, 2 * y + x)
                                }
                            }
                        }
                    }
                }
            } else if (total > 0) {
                MosaicTile(roll, p, 0)
            } else {
                Icon(Icons.Default.Movie, null, tint = Color.White.copy(alpha = 0.25f), modifier = Modifier.size(40.dp).align(Alignment.Center))
            }
            if (roll.coming > 0) {
                CircularProgressIndicator(
                    modifier = Modifier.align(Alignment.BottomEnd).padding(8.dp).size(20.dp),
                    strokeWidth = 2.dp
                )
            }
        }
        Column(modifier = Modifier.padding(horizontal = 4.dp)) {
            Text(roll.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            val sub = when {
                roll.photos.isEmpty() && roll.ghosts.isNotEmpty() -> "${roll.totalCount} photo${if (roll.totalCount == 1) "" else "s"} · on Mini PC"
                roll.ghosts.isNotEmpty() -> "${roll.photos.size} of ${roll.totalCount} on this device"
                else -> "${roll.totalCount} photo${if (roll.totalCount == 1) "" else "s"}" + (if (roll.films.size > 1) " · ${roll.films.size} films" else "") +
                    when {
                        roll.doneCount == 0 -> ""
                        roll.doneCount == roll.totalCount -> " · all converted"
                        else -> " · ${roll.doneCount} converted"
                    }
            }
            Text(sub, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2)
        }
    }
}

@Composable
private fun MosaicTile(roll: RollModel, local: List<PhotoModel>, idx: Int) {
    when {
        idx < local.size -> PhotoThumbView(local[idx])
        idx - local.size < roll.ghosts.size -> GhostThumbView(roll, roll.ghosts[idx - local.size], badge = false)
        else -> Box(Modifier.fillMaxSize().background(FilmCard))
    }
}

@Composable
fun PhotoThumbView(photo: PhotoModel, modifier: Modifier = Modifier.fillMaxSize()) {
    Box(modifier = modifier.background(FilmCard), contentAlignment = Alignment.Center) {
        val bm = photo.thumb
        if (bm != null) {
            Image(
                bitmap = bm.asImageBitmap(),
                contentDescription = photo.title,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
        } else if (photo.failed != null) {
            Icon(Icons.Default.Warning, null, tint = Color.White.copy(alpha = 0.5f))
        } else {
            CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
        }
    }
}

/** Decoded small pictures. A long roll has hundreds, so only the ones on screen and a few more are kept. */
private val pictures = object : android.util.LruCache<ByteArray, android.graphics.Bitmap>(64 shl 20) {
    override fun sizeOf(key: ByteArray, value: android.graphics.Bitmap) = value.allocationByteCount
}

@Composable
internal fun rememberPicture(jpg: ByteArray?): android.graphics.Bitmap? {
    var bm by remember(jpg) { mutableStateOf(jpg?.let { pictures.get(it) }) }
    LaunchedEffect(jpg) {
        if (jpg != null && bm == null) bm = withContext(Dispatchers.Default) {
            runCatching { android.graphics.BitmapFactory.decodeByteArray(jpg, 0, jpg.size) }.getOrNull()
        }?.also { pictures.put(jpg, it) }
    }
    return bm
}

/** Small sign on a photo you changed: a tick for converted, sliders for anything else. Nothing on a photo you did not touch. */
@Composable
fun MarkBadge(mark: Mark, modifier: Modifier = Modifier) {
    if (!mark.touched) return
    val done = mark == Mark.CONVERTED
    Box(
        modifier = modifier.padding(6.dp).size(18.dp).background(if (done) FilmAmber else Color.Black.copy(alpha = 0.6f), CircleShape),
        contentAlignment = Alignment.Center
    ) {
        Icon(if (done) Icons.Default.Check else Icons.Default.Tune, null, tint = if (done) Color.Black else FilmAmber, modifier = Modifier.size(12.dp))
    }
}

@Composable
fun GhostThumbView(roll: RollModel, name: String, badge: Boolean, selected: Boolean? = null, mark: Mark = Mark.NONE, modifier: Modifier = Modifier.fillMaxSize()) {
    Box(modifier = modifier.background(FilmCard), contentAlignment = Alignment.Center) {
        val small = roll.previews[name]
        val bm = rememberPicture(small?.jpg)
        if (bm != null) {
            // a picture of your own edit was already turned when it was drawn
            val rot = (((roll.saved[name]?.rot ?: 0) - (small?.rot ?: 0) + roll.turns * 0) * 90).toFloat()
            Image(
                bitmap = bm.asImageBitmap(),
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize().rotate(rot)
            )
        } else {
            Icon(Icons.Default.Photo, null, tint = Color.White.copy(alpha = 0.25f))
        }
        if (selected == true) {
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.35f)))
        }
        MarkBadge(mark, Modifier.align(Alignment.BottomStart))
        if (selected != null) {
            Icon(
                imageVector = if (selected) Icons.Default.CheckCircle else Icons.Default.RadioButtonUnchecked,
                contentDescription = null,
                tint = if (selected) FilmAmber else Color.White,
                modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp).size(22.dp)
            )
        } else if (badge) {
            Box(
                modifier = Modifier.align(Alignment.BottomEnd).padding(5.dp)
                    .background(Color.Black.copy(alpha = 0.6f), CircleShape).padding(4.dp)
            ) {
                if (roll.waiting[name] == true) {
                    CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = FilmAmber)
                } else {
                    Icon(
                        imageVector = if (roll.cloud[name] == true) Icons.Default.CloudDownload else Icons.Default.Schedule,
                        contentDescription = null,
                        tint = Color.White,
                        modifier = Modifier.size(14.dp)
                    )
                }
            }
        }
    }
}

@Composable
fun DownloadBanner(state: NegativesAppState, excludingRollId: String?) {
    val active = state.rolls.filter { state.downloadingRolls[it.id] == true && it.id != excludingRollId }
    val r = active.firstOrNull() ?: return
    val total = max(1, if (r.downloadBatchTotal > 0) r.downloadBatchTotal else r.totalCount)
    val done = if (r.downloadBatchTotal > 0) r.downloadBatchDone.coerceAtMost(total) else r.photos.size

    Surface(
        shape = RoundedCornerShape(18.dp),
        color = FilmCard,
        tonalElevation = 4.dp,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp)
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
        ) {
            CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp, color = FilmAmber)
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(
                    if (active.size == 1) "Downloading ${r.name}" else "Downloading ${active.size} rolls",
                    style = MaterialTheme.typography.labelLarge,
                    maxLines = 1, overflow = TextOverflow.Ellipsis
                )
                LinearProgressIndicator(
                    progress = { r.progress },
                    color = FilmAmber,
                    modifier = Modifier.fillMaxWidth().height(4.dp).clip(CircleShape)
                )
                Text(
                    "$done of $total · runs in background service",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            OutlinedButton(onClick = { active.forEach(state::pauseDownloads) }, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                Text("Pause")
            }
        }
    }
}

@Composable
private fun StartStatusBar(state: NegativesAppState) {
    when (val p = state.phase) {
        AppPhase.Starting -> Surface(shape = CircleShape, color = FilmCard) {
            Row(Modifier.padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                Text(if (state.engineMode == ConversionEngine.BUILTIN) "Starting Film Lab…" else "Starting Negative Lab Pro…", style = MaterialTheme.typography.bodySmall)
            }
        }
        is AppPhase.Failed -> Surface(shape = RoundedCornerShape(18.dp), color = FilmCard, modifier = Modifier.padding(horizontal = 16.dp)) {
            Row(Modifier.padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(p.message, style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                TextButton(onClick = { state.start() }) { Text("Retry") }
            }
        }
        else -> {}
    }
}

@Composable
private fun EmptyLibrary(onPickFiles: () -> Unit, onPickUsbFolder: () -> Unit) {
    Column(
        modifier = Modifier.fillMaxSize().padding(32.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center
    ) {
        Icon(Icons.Default.CameraRoll, null, tint = FilmAmber, modifier = Modifier.size(56.dp))
        Spacer(Modifier.height(14.dp))
        Text("No Rolls Yet", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(8.dp))
        Text(
            "Import raw photos of your negatives, connect a USB-C SD card reader, or connect your Mini PC in Settings to sync all your film rolls.",
            textAlign = TextAlign.Center,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        Spacer(Modifier.height(20.dp))
        Button(onClick = onPickFiles) {
            Icon(Icons.Default.Add, null); Spacer(Modifier.width(8.dp)); Text("Import RAW Files")
        }
        Spacer(Modifier.height(10.dp))
        OutlinedButton(onClick = onPickUsbFolder) {
            Icon(Icons.Default.Usb, null); Spacer(Modifier.width(8.dp)); Text("Import USB-C / SD Folder")
        }
    }
}

@Composable
private fun AddressOnboarding(state: NegativesAppState) {
    var addr by remember { mutableStateOf("") }
    var bad by remember { mutableStateOf(false) }
    Column(
        modifier = Modifier.fillMaxSize().padding(28.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center
    ) {
        Icon(Icons.Default.CloudSync, null, tint = FilmAmber, modifier = Modifier.size(48.dp))
        Spacer(Modifier.height(12.dp))
        Text("Connect Your Mini PC", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(8.dp))
        Text(
            "Sync all your rolls, edits, rough-positive previews, and Negative Lab Pro from your Mini PC over HTTPS — or start right away with Built-in Film Lab.",
            textAlign = TextAlign.Center,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        Spacer(Modifier.height(16.dp))
        OutlinedTextField(
            value = addr,
            onValueChange = { addr = it; bad = false },
            label = { Text("https://host:10000/token") },
            singleLine = true,
            isError = bad,
            modifier = Modifier.fillMaxWidth()
        )
        if (bad) {
            Text("Enter a valid https:// or http:// server address", color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
        }
        Spacer(Modifier.height(12.dp))
        Button(
            onClick = { bad = !state.setServer(addr) },
            enabled = addr.isNotBlank(),
            modifier = Modifier.fillMaxWidth()
        ) { Text("Connect Mini PC") }
        Spacer(Modifier.height(12.dp))
        HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
        OutlinedButton(
            onClick = { state.setEngine(ConversionEngine.BUILTIN) },
            modifier = Modifier.fillMaxWidth()
        ) {
            Icon(Icons.Default.AutoAwesome, null); Spacer(Modifier.width(8.dp)); Text("Use Built-in Film Lab (Offline)")
        }
    }
}
