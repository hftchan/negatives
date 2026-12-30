package local.lrhost.negatives.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import local.lrhost.negatives.engine.ConversionEngine
import local.lrhost.negatives.engine.CropGrid
import local.lrhost.negatives.engine.NativeBridge
import local.lrhost.negatives.engine.NativeEngine
import local.lrhost.negatives.state.NegativesAppState
import java.io.File
import java.text.DateFormat
import java.util.Date

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    state: NegativesAppState,
    onClose: () -> Unit,
    onPickWatchFolder: () -> Unit
) {
    var addr by remember(state.serverAddress) { mutableStateOf(state.serverAddress) }
    var usedBytes by remember { mutableLongStateOf(-1L) }

    LaunchedEffect(Unit) {
        usedBytes = withContext(Dispatchers.IO) {
            File("${state.dataDir}/d").walkTopDown().filter { it.isFile }.sumOf { it.length() }
        }
    }

    Scaffold(
        containerColor = Color.Black,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Black),
                title = { Text("Settings", fontWeight = FontWeight.Bold) },
                navigationIcon = { IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Close") } }
            )
        }
    ) { pad ->
        Column(
            modifier = Modifier.fillMaxSize().padding(pad).verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            // 1. Conversion Engine
            SettingsCard("Conversion Engine") {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                    ConversionEngine.entries.forEachIndexed { idx, eng ->
                        SegmentedButton(
                            selected = state.engineMode == eng,
                            onClick = { state.setEngine(eng) },
                            shape = SegmentedButtonDefaults.itemShape(idx, ConversionEngine.entries.size)
                        ) { Text(eng.label) }
                    }
                }
                Text(
                    "Built-in Film Lab runs clean-room Beer–Lambert optical density & RA-4 print math natively at 120 Hz with zero limits and no Mini PC required. Switch anytime to use Negative Lab Pro.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }

            // 2. Pixel 6 Pro & Android 17 Hardware Dashboard (Android Exclusive!)
            SettingsCard("Pixel Hardware & Android 17 Engine") {
                val hw = state.hw
                InfoRow("Device / SoC", "${hw.deviceModel} (${hw.socModel})")
                InfoRow("RAM Tier", "%.1f GB · %s".format(hw.totalRamGB, hw.tier.label))
                InfoRow("GPU & Cache", "${hw.gpuRenderer} · ${hw.previewCacheBytes shr 20} MiB VRAM pool")
                InfoRow("Display / ADPF", "${hw.displayRefreshHz.toInt()} Hz${if (hw.wideGamutActive) " · Display P3" else ""}${if (hw.adpfActive) " · ADPF active" else ""}")
                InfoRow("Prefetch & Lanes", "N±${hw.neighborPrefetchRadius} swipe cache · up to ${hw.maxFullExportLanes} export lanes")
                InfoRow("Thermal / Page Size", "${hw.thermalLabel()} · ${hw.pageSizeBytes / 1024} KB ELF aligned")

                Button(
                    onClick = { state.runHardwareBenchmark() },
                    enabled = !state.benchRunning,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    if (state.benchRunning) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.Black)
                    else Icon(Icons.Default.Speed, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(if (state.benchRunning) "Benchmarking…" else "Run On-Device Hardware Benchmark")
                }

                state.benchResult?.let { b ->
                    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                    InfoRow("CPU Memory Bandwidth", "%.1f GB/s".format(b.memcpyGBps))
                    b.rawDecodeMs?.let { InfoRow("2200px RAW Decode", "$it ms") }
                    InfoRow("Available RAM / Thermal", "%.1f GB free · %s".format(b.availRamGB, b.thermal))
                }
            }

            // 3. Direct USB-C / Watch Folder Import (Android Exclusive!)
            SettingsCard("USB-C SD Card & Folder Import") {
                Text(
                    "Plug a Fujifilm camera or SD card reader directly into USB-C, or pick any Syncthing/local folder to import entire rolls in one tap.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                OutlinedButton(onClick = onPickWatchFolder, modifier = Modifier.fillMaxWidth()) {
                    Icon(Icons.Default.Usb, null); Spacer(Modifier.width(8.dp))
                    Text(if (state.watchFolderUri == null) "Choose Folder / USB-C Card" else "Import from Watch / USB Folder")
                }
            }

            // 4. Mini PC Sync Server
            SettingsCard("Mini PC Sync Server") {
                OutlinedTextField(
                    value = addr,
                    onValueChange = { addr = it },
                    label = { Text("https://host:10000/token") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                if (addr.trim() != state.serverAddress) {
                    Button(onClick = {
                        if (!state.setServer(addr)) state.say("Invalid server address")
                    }, modifier = Modifier.fillMaxWidth()) { Text("Save Address & Connect") }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Button(onClick = { state.syncNow(verbose = true) }, enabled = state.canSync && !state.syncingRolls) {
                        Icon(Icons.Default.Sync, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp)); Text("Sync Now")
                    }
                    if (state.lastSyncMs > 0L) {
                        Text(DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(state.lastSyncMs)), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                state.syncIssue?.let { Text(it, color = FilmAmber, style = MaterialTheme.typography.bodySmall) }
            }

            // 5. On-Device Offline Pack
            SettingsCard("100% Local Offline Mode") {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Offline Mode", modifier = Modifier.weight(1f))
                    Switch(checked = state.offlineMode, onCheckedChange = { state.setOffline(it) })
                }
                InfoRow("Plug-in Bundle", if (NativeBridge.loaded && NativeBridge.nativeNetCached("/bundle") != 0) "Cached on device" else "Not synced")
                InfoRow("Camera Profiles", if (state.dcpCount > 0) "${state.dcpCount} profiles cached" else if (NativeEngine.hasPack()) "Ready on device" else "On demand")
                if (state.looksTotal > 0) InfoRow("Film Looks", "${state.looksCached} / ${state.looksTotal} cached")
                OutlinedButton(
                    onClick = { state.stockOfflinePack() },
                    enabled = !state.offlineMode && !state.syncingOffline && state.serverAddress.isNotEmpty(),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    if (state.syncingOffline) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                    else Icon(Icons.Default.CloudDownload, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp)); Text("Sync Full Offline Pack (1,130 Cameras)")
                }
            }

            // 6. Editor & Theme
            SettingsCard("Editor & Appearance") {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Show Filmstrip", modifier = Modifier.weight(1f))
                    Switch(checked = state.showFilmstrip, onCheckedChange = { state.setStripVisible(it) })
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Material You Dynamic Accent", modifier = Modifier.weight(1f))
                    Switch(checked = state.dynamicColor, onCheckedChange = { state.setDynamicAccent(it) })
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Default Crop Grid", modifier = Modifier.weight(1f))
                    var open by remember { mutableStateOf(false) }
                    Box {
                        OutlinedButton(onClick = { open = true }) { Text(state.cropGrid.label) }
                        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                            CropGrid.entries.forEach { g -> DropdownMenuItem(text = { Text(g.label) }, onClick = { open = false; state.setGrid(g) }) }
                        }
                    }
                }
            }

            // 7. Negative Lab Pro & Storage
            SettingsCard("Negative Lab Pro & Storage") {
                OutlinedButton(
                    onClick = { onClose(); state.engine?.callLua("LR.manager()") },
                    enabled = state.pluginReady,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Icon(Icons.Default.Key, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp)); Text("Licence & Plug-in Settings")
                }
                InfoRow("Photos & Cache Used", if (usedBytes >= 0) formatBytes(usedBytes) else "Calculating…")
                Text(
                    "Negatives Android ${androidx.compose.ui.platform.LocalContext.current.let { it.packageManager.getPackageInfo(it.packageName, 0).versionName }} · Target Android 17 (API 37) · OpenGL ES 3 + LibRaw + ImageMagick Q16 + libjxl + Ultra HDR",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            Spacer(Modifier.height(24.dp))
        }
    }
}

@Composable
private fun SettingsCard(title: String, content: @Composable ColumnScope.() -> Unit) {
    Column(
        modifier = Modifier.fillMaxWidth().background(FilmCard, RoundedCornerShape(16.dp)).padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        Text(title, style = MaterialTheme.typography.titleSmall, color = FilmAmber, fontWeight = FontWeight.SemiBold)
        content()
    }
}

@Composable
private fun InfoRow(label: String, value: String) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.width(12.dp))
        Text(value, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
    }
}
