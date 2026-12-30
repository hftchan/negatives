package local.lrhost.negatives

import android.Manifest
import android.content.Intent
import android.content.pm.ActivityInfo
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import local.lrhost.negatives.engine.ExportOptions
import local.lrhost.negatives.state.ExportDestination
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.RollModel
import local.lrhost.negatives.ui.*

class MainActivity : ComponentActivity() {
    private lateinit var state: NegativesAppState
    private var pendingImportRoll: RollModel? = null
    private var pendingSafExportOptions: ExportOptions? = null
    private var watchFolderPickMode = false

    private val photoPicker = registerForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { uris ->
        if (uris.isNotEmpty()) state.importUris(uris, pendingImportRoll)
        pendingImportRoll = null
    }

    private val filePicker = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isNotEmpty()) state.importUris(uris, pendingImportRoll)
        pendingImportRoll = null
    }

    private val usbFolderPicker = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        if (uri != null) state.importSafFolder(uri, saveAsWatchFolder = watchFolderPickMode)
        watchFolderPickMode = false
    }

    private val safExportFolderPicker = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        val opts = pendingSafExportOptions
        val photos = state.exportChoosing?.filter { it.shot != null }
        if (uri != null && opts != null && !photos.isNullOrEmpty()) {
            state.startExport(photos, opts, ExportDestination.FOLDER, safTreeUri = uri)
        }
        pendingSafExportOptions = null
    }

    private val permLauncher = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { /* optional runtime perms */ }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        state = (application as NegativesApplication).appState
        configurePixelDisplay()
        requestAndroid17Permissions()
        state.start()
        handleIncomingIntent(intent)

        setContent {
            NegativesTheme(dynamicColor = state.dynamicColor) {
                Box(modifier = Modifier.fillMaxSize()) {
                    when {
                        state.showSettings -> {
                            BackHandler { state.showSettings = false }
                            SettingsScreen(
                                state = state,
                                onClose = { state.showSettings = false },
                                onPickWatchFolder = { watchFolderPickMode = true; usbFolderPicker.launch(null) }
                            )
                        }
                        state.reportRoll != null -> {
                            BackHandler { state.reportRoll = null }
                            ReportScreen(roll = state.reportRoll!!, state = state, onClose = { state.reportRoll = null })
                        }
                        state.currentPhoto != null && state.activeRoll != null -> {
                            BackHandler(enabled = !state.editingFilm) { state.currentPhoto = null }
                            EditorScreen(
                                roll = state.activeRoll!!,
                                state = state,
                                onBack = { state.currentPhoto = null }
                            )
                        }
                        state.activeRoll != null -> {
                            BackHandler { state.activeRoll = null }
                            RollScreen(
                                roll = state.activeRoll!!,
                                state = state,
                                onBack = { state.activeRoll = null },
                                onEditPhoto = { p -> state.currentPhoto = p },
                                onPickFiles = { r -> pendingImportRoll = r; filePicker.launch(arrayOf("*/*")) }
                            )
                        }
                        else -> {
                            LibraryScreen(
                                state = state,
                                onOpenRoll = { r -> state.activeRoll = r },
                                onPickPhotos = { r ->
                                    pendingImportRoll = r
                                    photoPicker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                                },
                                onPickFiles = { r -> pendingImportRoll = r; filePicker.launch(arrayOf("*/*")) },
                                onPickUsbFolder = { watchFolderPickMode = false; usbFolderPicker.launch(null) }
                            )
                        }
                    }

                    // Export Sheet
                    state.exportChoosing?.let { list ->
                        ExportSheetDialog(
                            photos = list,
                            state = state,
                            onDismiss = { state.exportChoosing = null },
                            onChooseSafFolder = { opts -> pendingSafExportOptions = opts; safExportFolderPicker.launch(null) },
                            onShareUris = { uris -> shareFiles(uris) }
                        )
                    }

                    // Negative Lab Pro modal dialog windows (licence, info, settings)
                    state.activeSheet?.let { w -> PluginWindowDialog(w, state) }

                    // NLP Ask Dialog
                    state.askDialog?.let { ask ->
                        AlertDialog(
                            onDismissRequest = { state.askDialog = null },
                            title = { Text(ask.title) },
                            text = { Text(ask.text, Modifier.verticalScroll(rememberScrollState())) },
                            confirmButton = {
                                val first = ask.buttons.firstOrNull()
                                if (first != null) {
                                    Button(onClick = { if (ask.id.isNotEmpty()) state.engine?.answerAsk(ask.id, first.second); state.askDialog = null }) { Text(first.first) }
                                }
                            },
                            dismissButton = {
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    ask.buttons.drop(1).forEach { (label, valStr) ->
                                        TextButton(onClick = { state.engine?.answerAsk(ask.id, valStr); state.askDialog = null }) { Text(label) }
                                    }
                                }
                            }
                        )
                    }

                    // NLP Network Relay Allow Dialog
                    state.allowDialog?.let { allow ->
                        AlertDialog(
                            onDismissRequest = { state.engine?.allowed(allow.id, false); state.allowDialog = null },
                            title = { Text("Let the plug-in use the internet?") },
                            text = { Text("It wants to reach ${allow.host}. The request goes through your mini PC.") },
                            confirmButton = {
                                Button(onClick = { state.engine?.allowed(allow.id, true); state.allowDialog = null }) { Text("Allow") }
                            },
                            dismissButton = {
                                TextButton(onClick = { state.engine?.allowed(allow.id, false); state.allowDialog = null }) { Text("Not now") }
                            }
                        )
                    }

                    // Floating Toast
                    AnimatedVisibility(
                        visible = state.toast != null,
                        modifier = Modifier.align(Alignment.TopCenter).statusBarsPadding().padding(top = 8.dp, start = 20.dp, end = 20.dp)
                    ) {
                        state.toast?.let { msg ->
                            Surface(
                                color = FilmCard.copy(alpha = 0.95f),
                                shape = RoundedCornerShape(22.dp),
                                shadowElevation = 6.dp,
                                onClick = { state.toast = null }
                            ) {
                                Text(msg, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.padding(horizontal = 18.dp, vertical = 10.dp))
                            }
                        }
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        if (state.canSync && state.phase is local.lrhost.negatives.state.AppPhase.Ready) {
            state.syncNow()
            state.startLiveSync()
        }
    }

    override fun onStop() {
        super.onStop()
        state.stopLiveSync()
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= TRIM_MEMORY_RUNNING_CRITICAL) {
            state.engine?.relieveMemoryPressure()
        }
    }

    /** Unlocks Pixel 6 Pro's 120 Hz LTPO OLED + Wide-Gamut Display P3 color mode. */
    private fun configurePixelDisplay() {
        runCatching {
            window.colorMode = ActivityInfo.COLOR_MODE_WIDE_COLOR_GAMUT
            val disp = display ?: return
            val bestMode = disp.supportedModes.maxByOrNull { it.refreshRate }
            if (bestMode != null) {
                state.hw.displayRefreshHz = bestMode.refreshRate
                val lp = window.attributes
                lp.preferredDisplayModeId = bestMode.modeId
                window.attributes = lp
            }
        }
    }

    private fun requestAndroid17Permissions() {
        val needed = ArrayList<String>()
        if (Build.VERSION.SDK_INT >= 33) needed.add(Manifest.permission.POST_NOTIFICATIONS)
        if (Build.VERSION.SDK_INT >= 37) needed.add("android.permission.ACCESS_LOCAL_NETWORK")
        if (needed.isNotEmpty()) permLauncher.launch(needed.toTypedArray())
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val uris = ArrayList<Uri>()
        when (intent.action) {
            Intent.ACTION_VIEW -> intent.data?.let(uris::add)
            Intent.ACTION_SEND -> {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let(uris::add)
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let(uris::addAll)
            }
        }
        if (uris.isNotEmpty()) state.importUris(uris, null, "Shared Scans")
    }

    private fun shareFiles(uris: List<Uri>) {
        val intent = if (uris.size == 1) {
            Intent(Intent.ACTION_SEND).apply {
                type = "*/*"
                putExtra(Intent.EXTRA_STREAM, uris[0])
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        } else {
            Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                type = "*/*"
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        }
        startActivity(Intent.createChooser(intent, "Share Exported Photos"))
    }
}
