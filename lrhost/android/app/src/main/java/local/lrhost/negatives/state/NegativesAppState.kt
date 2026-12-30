package local.lrhost.negatives.state

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.net.Uri
import android.provider.OpenableColumns
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import androidx.documentfile.provider.DocumentFile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import local.lrhost.negatives.BuildConfig
import local.lrhost.negatives.engine.*
import local.lrhost.negatives.service.TransferService
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max
import kotlin.math.min

data class SavedEdit(
    val rot: Int = 0,
    val snap: String? = null,
    val framing: Framing = Framing(),
    val versions: List<EditVersion> = emptyList(),
    val filmLab: FilmLab.Recipe? = null,
    val updatedAt: Long = 0L
)

class PhotoModel(val roll: RollModel, val name: String, dataDir: String) {
    val id: String = "${roll.id}/$name"
    val src = PhotoSource("$dataDir/d/raw/${roll.id}/$name", "$dataDir/d/c/${roll.id}/$name")
    val title: String get() = name.substringBeforeLast('.')

    var shot by mutableStateOf<LoadedShot?>(null)
    var settings by mutableStateOf(JSONObject().put("CropLeft", 0.0).put("CropRight", 1.0).put("CropTop", 0.0).put("CropBottom", 1.0))
    var version by mutableIntStateOf(0)
    var rot by mutableIntStateOf(0)
    var snap: String? = null
    var framing by mutableStateOf(Framing())
    var versions by mutableStateOf<List<EditVersion>>(emptyList())
    var filmLab by mutableStateOf<FilmLab.Recipe?>(null)
    var thumb by mutableStateOf<Bitmap?>(null)
    var done by mutableStateOf(false)
    var failed by mutableStateOf<String?>(null)
    var cachedPlan: Pair<Int, DevelopPlan>? = null
    var thumbUploadedVersion = -1
    var dirty = false
    /** the small picture on the device is still being read */
    var thumbComing = false
    /** what you changed: 1 light or colour, 2 the crop, 4 the white balance */
    var touch by mutableIntStateOf(0)
    /** Light or colour of your own. Until then the grids show the automatic print. */
    val own: Boolean get() = (touch and 1) != 0 || filmLab != null
    val mark: Mark
        get() = when {
            done -> Mark.CONVERTED
            touch != 0 || filmLab != null || framing != Framing() || versions.isNotEmpty() || roll.turned.containsKey(name) -> Mark.ADJUSTED
            else -> Mark.NONE
        }

    /** Looks again at what you changed; cheap enough for every slider step. */
    fun judge() {
        val h = shot
        touch = if (h == null) snap?.let { NativeBridge.nativeTouched(it, 0.0, 0.0) } ?: 0
        else NativeBridge.nativeTouched(jsonToLua(settings), h.wb[0], h.wb[1])
    }

    val eid: Int? get() = shot?.id
    val crop: DoubleArray get() = cropBox(settings)
    val pixels: Pair<Int, Int>
        get() {
            val h = shot ?: return Pair(0, 0)
            val b = crop
            val w = ((b[2] - b[0]) * h.w).toInt()
            val k = ((b[3] - b[1]) * h.h).toInt()
            return if ((rot and 1) == 1) Pair(k, w) else Pair(w, k)
        }
}

/** A quick tunnel's address: it changes at every restart of the tunnel. */
internal fun temporaryAddress(a: String): Boolean = runCatching { java.net.URI(a).host?.endsWith(".trycloudflare.com") }.getOrNull() == true
/** The address that never changes, when the mini PC says one. Only over https, and only for the key this phone already has. */
internal fun homeAddress(said: String?, server: String): String? = runCatching {
    val new = java.net.URI(said ?: return null)
    val key = new.path.orEmpty().trimEnd('/').substringAfterLast('/')
    said.takeIf { new.scheme == "https" && new.host != null && new.userInfo == null && new.query == null && !temporaryAddress(it) && key.length >= 20 &&
        key == java.net.URI(server).path.orEmpty().trimEnd('/').substringAfterLast('/') && it != server }
}.getOrNull()
/** Why the mini PC did not answer, and what to do about it. */
internal fun explainLost(e: Throwable?, code: Int, server: String, network: Boolean): String = when {
    !network -> "No internet connection. Edits are kept here and sent later."
    temporaryAddress(server) -> "This phone still has a temporary mini PC address, and that one has stopped working. Rolls, colours and pictures are missing until you put in the permanent address."
    code == 401 || code == 403 || code == 404 -> "The mini PC answered, but the key at the end of its address is not right. Copy the whole address again."
    server.startsWith("http://") -> "The mini PC can’t be reached. Turn on Tailscale, or use the address that starts with https."
    else -> "The mini PC can’t be reached, so new rolls, colours and pictures may be missing. Edits are kept here and sent later."
}

class RollModel(val id: String, name: String) {
    var name by mutableStateOf(name)
    val photos = mutableStateListOf<PhotoModel>()
    val ghosts = mutableStateListOf<String>()
    val cloud = mutableStateMapOf<String, Boolean>()
    val previews = mutableStateMapOf<String, SyncClient.Preview>()
    val waiting = mutableStateMapOf<String, Boolean>()
    val saved = ConcurrentHashMap<String, SavedEdit>()
    val sizes = ConcurrentHashMap<String, Long>()
    val removed = ConcurrentHashMap<String, Long>()

    var coming by mutableIntStateOf(0)
    var opened = false
    var gone = false
    var updatedAt by mutableLongStateOf(0L)
    var nameUpdatedAt: Long = 0L
    var paused by mutableStateOf(false)
    var previewsTried = false
    var downloadBatchTotal by mutableIntStateOf(0)
    var downloadBatchDone by mutableIntStateOf(0)
    val fractions = mutableStateMapOf<String, Float>()
    val progress get() = ((downloadBatchDone + fractions.values.sum()) / downloadBatchTotal.coerceAtLeast(1)).coerceIn(0f, 1f)
    var loadingPreviews by mutableStateOf(false)
    var waitingWifi by mutableStateOf(false)
    var previewNotice by mutableStateOf("")
    var heldDownloads by mutableStateOf(emptyList<String>())
    var retries = 0
    var openNext: String? = null
    val queue = ArrayDeque<String>()
    var downloadJob: Job? = null
    var uploadJob: Job? = null
    var uploadAgain = false
    var refreshJob: Job? = null

    // What was found out without you, which photos you turned yourself, and the films in this roll (Smart.kt)
    val seen = ConcurrentHashMap<String, Seen>()
    val turned = mutableStateMapOf<String, Boolean>()
    var films by mutableStateOf<List<FilmPart>>(emptyList())
    /** goes up when something about photos that are not here changed */
    var turns by mutableIntStateOf(0)
    /** the photos on this device by name */
    var here by mutableStateOf<Map<String, PhotoModel>>(emptyMap())
    val filmNames = HashMap<String, String>()
    var filmNamesAt = 0L
    val marks = HashMap<String, Pair<Long, Mark>>()
    var studying = false
    var studyAgain = false
    /** every photo by name, in the order they were scanned */
    val order: List<String> get() = (photos.map { it.name } + ghosts).distinct().sortedWith(::compareNames)

    val doneCount: Int get() = photos.count { it.done }
    val totalCount: Int get() = photos.size + ghosts.size
}

class FilmLabSession(val photos: List<PhotoModel>) {
    val backups: Map<String, Triple<String, FilmLab.Recipe?, Boolean>> = photos.associate {
        it.id to Triple(it.settings.toString(), it.filmLab, it.done)
    }
    /** Preview drafts taken over in this session; once applied they are part of the edit. */
    val usedDrafts = HashSet<String>()
}

class PlugNode(j: JSONObject, val window: PlugWindow) {
    val id: Int = j.optInt("id", 0)
    val kind: String = j.optString("kind", "")
    val sliderKey: String? = j.optString("sliderKey", "").takeIf { it.isNotEmpty() }
    val kids: List<PlugNode> = (j.optJSONArray("kids") ?: JSONArray()).let { arr ->
        (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.let { c -> PlugNode(c, window) } }
    }
    val tap: Boolean = j.optBoolean("tap", false)
    val bold: Boolean = j.optString("font", "").contains("bold")
    val integral: Boolean = j.optBoolean("integral", false)
    val immediate: Boolean = j.optBoolean("immediate", false)
    val fill: Boolean = j.optBoolean("fill", false)
    val chars: Double = j.optDouble("chars", 0.0)

    var state by mutableStateOf(JSONObject())
    var sliderValue by mutableStateOf(0.0)
    var textValue by mutableStateOf("")
    var held = false
    var pendingSlide: Double? = null
    var slideBusy = false

    init { window.nodes[id] = this }

    val hidden: Boolean get() = state.optBoolean("hidden", false)
    val off: Boolean get() = state.optBoolean("off", false)
    val title: String get() = state.optString("title", "")
    val index: Int get() = state.optInt("index", 1)
    val tip: String? get() = state.optString("tip", "").takeIf { it.isNotEmpty() }
    val on: Boolean get() = state.optBoolean("on", false)
    val minVal: Double get() = state.optDouble("min", 0.0)
    val maxVal: Double get() = max(minVal + 1e-6, state.optDouble("max", 1.0))

    fun press() = window.engine.tap(id)
    fun send(v: Any?) = window.engine.setControl(id, v)

    fun slide(v: Double, scope: CoroutineScope) {
        val nv = if (integral) Math.round(v).toDouble() else v
        if (nv == sliderValue) return
        sliderValue = nv
        pendingSlide = nv
        if (slideBusy) return
        slideBusy = true
        scope.launch {
            try {
                while (!window.closed) {
                    val next = pendingSlide ?: break
                    pendingSlide = null
                    window.engine.setControlNow(id, next)
                }
                if (!held && !window.closed) window.engine.callLua("LR.sliding=0")
            } finally {
                slideBusy = false
            }
        }
    }

    fun endSlide() {
        held = false
        if (!slideBusy) window.engine.callLua("LR.sliding=0")
    }
}

class PlugWindow(j: JSONObject, val engine: NativeEngine) {
    val uid: String = UUID.randomUUID().toString()
    val title: String = j.optString("title", "")
    val action: String = j.optString("action", "OK")
    val cancel: String = j.optString("cancel", "")
    val other: String = j.optString("other", "")
    val nodes = HashMap<Int, PlugNode>()
    val root: PlugNode = PlugNode(j.optJSONObject("root") ?: JSONObject(), this)
    val accessory: PlugNode? = j.optJSONObject("accessory")?.let { PlugNode(it, this) }
    val isPanel: Boolean = nodes.values.count { it.kind == "slider" } > 3
    var closed = false
    var rev by mutableIntStateOf(0)

    fun update(list: JSONArray) {
        for (i in 0 until list.length()) {
            val o = list.optJSONObject(i) ?: continue
            val n = nodes[o.optInt("id", -1)] ?: continue
            n.state = o
            if (n.kind == "slider") {
                if (!n.held && !n.slideBusy && n.pendingSlide == null) n.sliderValue = o.optDouble("value", 0.0)
            } else if (o.has("value") && o.opt("value") is String) {
                n.textValue = o.optString("value", "")
            }
        }
        rev++
    }

    val outerTabs: PlugNode?
        get() {
            var n: PlugNode = root
            while (n.kind == "column" || n.kind == "view") {
                val visible = n.kids.filter { !it.hidden }
                if (visible.size != 1) return null
                n = visible[0]
            }
            return if (n.kind == "tab_view") n else null
        }

    fun visibleSliders(): List<Pair<PlugNode, SliderPreset.Entry>> {
        val out = ArrayList<Pair<PlugNode, SliderPreset.Entry>>()
        fun visit(n: PlugNode) {
            if (n.hidden || n.off) return
            if (n.kind == "tab_view") {
                n.kids.getOrNull(n.index - 1)?.let(::visit)
                return
            }
            val k = n.sliderKey
            if (!k.isNullOrEmpty() && n.minVal < n.maxVal && n.sliderValue in n.minVal..n.maxVal) {
                out.add(Pair(n, SliderPreset.Entry(k, n.minVal, n.maxVal, n.sliderValue)))
            }
            n.kids.forEach(::visit)
        }
        visit(root)
        val counts = out.groupingBy { it.second.key }.eachCount()
        return out.filter { counts[it.second.key] == 1 }
    }
}

data class AskDialog(val id: String, val title: String, val text: String, val buttons: List<Pair<String, String>>)
data class AllowDialog(val id: Int, val host: String)
data class ExportProgressState(
    val photos: List<PhotoModel>,
    val options: ExportOptions,
    val destination: ExportDestination,
    val safTreeUri: Uri? = null
) {
    var done by mutableIntStateOf(0)
    var totalBytes by mutableLongStateOf(0L)
    val failed = mutableStateListOf<String>()
    val files = mutableStateListOf<File>()
    var finished by mutableStateOf(false)
    var stopRequested by mutableStateOf(false)
    var activeLanes by mutableIntStateOf(0)
}

enum class ExportDestination { GALLERY, FOLDER, SHARE }

sealed class AppPhase {
    data object Starting : AppPhase()
    data object Ready : AppPhase()
    data object Address : AppPhase()
    data class Failed(val message: String) : AppPhase()
}

data class HardwareBenchResult(
    val memcpyGBps: Double,
    val rawDecodeMs: Long?,
    val gpuFps: Double,
    val pageSizeKB: Int,
    val totalRamGB: Double,
    val availRamGB: Double,
    val thermal: String
)

class NegativesAppState(val context: Context) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val hw = HardwareProfile(context)
    val dataDir = File(context.filesDir, "Negatives").absolutePath
    private val prefs = context.getSharedPreferences("negatives_prefs", Context.MODE_PRIVATE)

    var engine: NativeEngine? = null
        private set

    var phase by mutableStateOf<AppPhase>(AppPhase.Starting)
    val rolls = mutableStateListOf<RollModel>()
    var activeRoll by mutableStateOf<RollModel?>(null)
    var currentPhoto by mutableStateOf<PhotoModel?>(null)
    var filmLabSession by mutableStateOf<FilmLabSession?>(null)
    /** Film Lab 2: the next tap on the photo names something grey. */
    var greyPick by mutableStateOf(false)
    enum class DustTool { DOT, HAIR }
    /** What a tap on the photo does while the Repair tab's tool is on. */
    var dustTool by mutableStateOf<DustTool?>(null)
    /** Radius on the screen in dp, so zooming in makes it finer. */
    var dustSize by mutableStateOf(14.0)
    /** The first end of a hair. */
    var hairFrom by mutableStateOf<Pair<Double, Double>?>(null)
    /** Which dodge or burn has its dots on the photo. */
    var lightAt by mutableStateOf<Int?>(null)
    /** Show in colour what is pure black or white. */
    var showClipping by mutableStateOf(false)
    val plugWindows = mutableStateListOf<PlugWindow>()
    var toast by mutableStateOf<String?>(null)
    var plugBusy by mutableStateOf(false)
    var plugProgress by mutableStateOf("")
    var pluginReady by mutableStateOf(false)
    var online by mutableStateOf(false)
    var showSettings by mutableStateOf(false)
    var exportChoosing by mutableStateOf<List<PhotoModel>?>(null)
    var exportJob by mutableStateOf<ExportProgressState?>(null)
    var askDialog by mutableStateOf<AskDialog?>(null)
    var allowDialog by mutableStateOf<AllowDialog?>(null)
    var syncIssue by mutableStateOf<String?>(null)
    private var serverFull = false // the mini PC refused a photo for lack of space
    /** why the mini PC cannot be reached; null when it answered last time */
    var lost by mutableStateOf<String?>(null)
    /** the album whose report is on the screen */
    var reportRoll by mutableStateOf<RollModel?>(null)
    var syncingRolls by mutableStateOf(false)
    var lastSyncMs by mutableLongStateOf(0L)
    var dcpCount by mutableIntStateOf(0)
    var looksTotal by mutableIntStateOf(0)
    var looksCached by mutableIntStateOf(0)
    var syncingOffline by mutableStateOf(false)
    val downloadingRolls = mutableStateMapOf<String, Boolean>()
    var gpuRedrawTick by mutableIntStateOf(0)
    var liveSyncConnected by mutableStateOf(false)
    var copiedFilmLook by mutableStateOf<FilmLab.Recipe?>(null)
    var benchResult by mutableStateOf<HardwareBenchResult?>(null)
    var benchRunning by mutableStateOf(false)

    // User preferences (synced with Mini PC & local Android extras)
    var engineMode by mutableStateOf(ConversionEngine.fromLabel(prefs.getString("conversionEngine", ConversionEngine.BUILTIN.label)))
    var offlineMode by mutableStateOf(prefs.getBoolean("offlineMode", false))
    var showFilmstrip by mutableStateOf(prefs.getBoolean("editor.strip", true))
    var cropGrid by mutableStateOf(CropGrid.fromLabel(prefs.getString("editor.grid", CropGrid.THIRDS.label)))
    var dynamicColor by mutableStateOf(prefs.getBoolean("android.dynamicColor", false))
    var watchFolderUri by mutableStateOf(prefs.getString("android.watchFolder", null))
    var exportOptions by mutableStateOf(ExportOptions.fromJson(prefs.getString("export", null)?.let { runCatching { JSONObject(it) }.getOrNull() }))
    var sliderPresets by mutableStateOf(loadSliderPresets())
    var serverAddress by mutableStateOf("")

    val editingFilm: Boolean get() = plugWindows.isNotEmpty() || filmLabSession != null
    val activePanel: PlugWindow? get() = if (currentPhoto == null) null else plugWindows.firstOrNull { it.isPanel }
    val activeSheet: PlugWindow? get() = plugWindows.lastOrNull { !it.isPanel || currentPhoto == null }
    val canSync: Boolean get() = !offlineMode && serverAddress.isNotEmpty()

    private val byId = ConcurrentHashMap<Int, PhotoModel>()
    private val earlySettings = ConcurrentHashMap<Int, JSONObject>()
    /** The program that sees which way is up; 0 when this device cannot run it. First use reads the app package, so not on the main thread. */
    internal val orientNet: Long by lazy { if (NativeBridge.loaded) NativeBridge.nativeOrientOpen(context.assets) else 0L }
    private val inFlightLoad = ConcurrentHashMap.newKeySet<String>()
    private val changedPhotos = ConcurrentHashMap.newKeySet<PhotoModel>()
    private val saveJobs = ConcurrentHashMap<String, Job>()
    private val looksCache = ConcurrentHashMap<String, FilmLook?>()
    private val deletedRolls = ConcurrentHashMap<String, Long>()
    private var toastJob: Job? = null
    private var liveSyncJob: Job? = null
    private var midEditJob: Job? = null
    private var started = false
    private var convertSet: List<PhotoModel> = emptyList()

    // Callback wired by EditorScreen to push GPU texture uploads / drops
    var onGpuUpload: ((String, Pic, Int, String) -> Unit)? = null
    var onGpuDrop: ((String) -> Unit)? = null

    init {
        loadDeletedRolls()
    }

    private fun readBundledMiniPc(): String {
        val assetAddr = runCatching {
            context.assets.open("minipc.txt").bufferedReader().readText().trim()
        }.getOrDefault("")
        return assetAddr.ifEmpty { BuildConfig.DEFAULT_MINIPC }
    }

    fun start() {
        if (started) return
        started = true
        phase = AppPhase.Starting
        File(dataDir).mkdirs()
        if (NativeBridge.loaded) {
            NativeBridge.nativeNetStart(dataDir, readBundledMiniPc(), 0)
            NativeBridge.nativeCalDir("$dataDir/d/cal")
            if (offlineMode) NativeBridge.nativeNetOffline(1)
            serverAddress = NativeBridge.nativeNetServer()
        }
        engine = NativeEngine(dataDir, hw) { onEngineEvent(it) }
        restoreLocalRolls()

        scope.launch {
            val hostLua = context.assets.open("host.lua").readBytes()
            val sdkLua = context.assets.open("lrsdk.lua").readBytes()
            val hasBundle = NativeBridge.loaded && NativeBridge.nativeNetCached("/bundle") != 0
            val eng = engine!!
            if (serverAddress.isEmpty() && !hasBundle) {
                if (engineMode == ConversionEngine.BUILTIN) {
                    runCatching { eng.startStandalone(hostLua, sdkLua) }
                        .onSuccess {
                            pluginReady = eng.pluginReady
                            phase = AppPhase.Ready
                            dcpCount = eng.dcpPackCount
                            loadInitialLocalThumbs()
                        }
                        .onFailure { phase = AppPhase.Failed(it.message ?: "Start failed") }
                } else {
                    phase = AppPhase.Address
                }
                return@launch
            }
            val res = runCatching { eng.start(hostLua, sdkLua) }
            if (res.isSuccess) {
                pluginReady = eng.pluginReady
                phase = AppPhase.Ready
                dcpCount = eng.dcpPackCount
                loadInitialLocalThumbs()
                stockOfflinePack()
                syncAll()
                startLiveSync()
                resumePersistedDownloads()
            } else {
                // Always allow Built-in Film Lab standalone fallback!
                val fb = runCatching { eng.startStandalone(hostLua, sdkLua) }
                if (fb.isSuccess) {
                    pluginReady = eng.pluginReady
                    phase = AppPhase.Ready
                    dcpCount = eng.dcpPackCount
                    loadInitialLocalThumbs()
                    if (canSync) { syncAll(); startLiveSync(); resumePersistedDownloads() }
                } else {
                    val msg = res.exceptionOrNull()?.message ?: "Start failed"
                    phase = if (msg == "address") AppPhase.Address else AppPhase.Failed(msg)
                }
            }
        }
    }

    fun setEngine(mode: ConversionEngine) {
        engineMode = mode
        prefs.edit().putString("conversionEngine", mode.label).apply()
        if (mode == ConversionEngine.BUILTIN && phase != AppPhase.Ready) {
            started = false
            start()
        }
    }

    fun setOffline(on: Boolean) {
        offlineMode = on
        prefs.edit().putBoolean("offlineMode", on).apply()
        if (NativeBridge.loaded) {
            NativeBridge.nativeNetOffline(if (on) 1 else 0)
            if (!on) NativeBridge.nativeNetFlush()
        }
        if (on) stopLiveSync() else { syncNow(); startLiveSync() }
    }

    fun setStripVisible(on: Boolean) {
        showFilmstrip = on
        prefs.edit().putBoolean("editor.strip", on).putLong("prefTs.editor.strip", System.currentTimeMillis()).apply()
        syncNow()
    }
    fun setGrid(g: CropGrid) {
        cropGrid = g
        prefs.edit().putString("editor.grid", g.label).putLong("prefTs.editor.grid", System.currentTimeMillis()).apply()
        syncNow()
    }
    fun setDynamicAccent(on: Boolean) { dynamicColor = on; prefs.edit().putBoolean("android.dynamicColor", on).apply() }
    fun updateExportOptions(o: ExportOptions) {
        exportOptions = o
        prefs.edit().putString("export", o.toJson().toString()).putLong("prefTs.export", System.currentTimeMillis()).apply()
    }

    fun setServer(addr: String): Boolean {
        val clean = addr.trim()
        if (!NativeBridge.loaded || NativeBridge.nativeNetSet(clean) == 0) return false
        serverAddress = NativeBridge.nativeNetServer()
        lost = null
        stopLiveSync()
        if (phase != AppPhase.Ready || !pluginReady) {
            started = false
            start()
        } else {
            syncNow(verbose = true)
            startLiveSync()
        }
        return true
    }

    fun say(text: String) {
        toast = text
        toastJob?.cancel()
        toastJob = scope.launch {
            delay((2500L + text.length * 35L).coerceAtMost(7000L))
            toast = null
        }
    }

    // ---- Restore, Scan, Load, Thumbnails ----
    private fun restoreLocalRolls() {
        val sDir = File("$dataDir/d/s")
        sDir.listFiles()?.filter { it.name.endsWith(".json") }?.sortedBy { it.name }?.forEach { f ->
            val j = runCatching { JSONObject(f.readText()) }.getOrNull() ?: return@forEach
            val id = j.optString("id", "").takeIf { it.isNotEmpty() } ?: return@forEach
            val r = RollModel(id, j.optString("name", "Roll"))
            r.updatedAt = j.optLong("updatedAt", 0L)
            r.nameUpdatedAt = j.optLong("nameUpdatedAt", 0L)
            r.takeFilmNames(j)
            j.optJSONObject("photos")?.let { po ->
                for (k in po.keys()) {
                    val v = po.optJSONObject(k) ?: continue
                    val del = v.optLong("deletedAt", 0L)
                    if (del > 0L) { r.removed[k] = del; continue }
                    r.seen[k] = Seen.of(v)
                    // edits from before 3.7 do not say whether you turned it: then any turn counts
                    if (if (v.has("turned")) v.optBoolean("turned") else v.optInt("rot", 0) != 0) r.turned[k] = true
                    r.saved[k] = SavedEdit(
                        rot = v.optInt("rot", 0),
                        snap = v.optString("snap", "").takeIf { it.isNotEmpty() && !v.isNull("snap") },
                        framing = Framing(v.optDouble("angle", 0.0), v.optDouble("stretch", 0.0)),
                        versions = EditVersion.listFromJsonString(v.optString("versions", "")),
                        filmLab = v.optString("filmLab", "").takeIf { it.isNotEmpty() }?.let { runCatching { FilmLab.Recipe.fromJson(JSONObject(it)) }.getOrNull() },
                        updatedAt = v.optLong("updatedAt", 0L)
                    )
                }
            }
            rolls.add(r)
            loadCachedPreviews(r)
        }
        File("$dataDir/d/raw").listFiles()?.filter { it.isDirectory && !it.name.startsWith(".") }?.sortedBy { it.name }?.forEach { d ->
            if (rolls.none { it.id == d.name }) rolls.add(RollModel(d.name, nextRollName()))
        }
        for (r in rolls.toList()) {
            File("$dataDir/d/raw/${r.id}").listFiles()?.filter { it.name.startsWith(".") }?.forEach { it.delete() }
            scanRoll(r)
            if (r.photos.isEmpty() && r.saved.isEmpty()) deleteRollLocal(r)
        }
        sortRolls()
    }

    private fun nextRollName(): String {
        var n = 1
        while (rolls.any { it.name == "Roll $n" }) n++
        return "Roll $n"
    }

    fun newRoll(customName: String? = null): RollModel {
        val rand = (1..3).map { ('a'..'z').random() }.joinToString("")
        val id = java.lang.Long.toString(System.currentTimeMillis(), 36) + rand
        val r = RollModel(id, customName?.takeIf { it.isNotBlank() } ?: nextRollName())
        r.updatedAt = System.currentTimeMillis()
        rolls.add(0, r)
        return r
    }

    fun sortRolls() {
        val sorted = rolls.sortedWith(compareByDescending<RollModel> { it.updatedAt }.thenByDescending { it.id })
        rolls.clear(); rolls.addAll(sorted)
    }

    fun scanRoll(r: RollModel): List<PhotoModel> {
        val have = r.photos.mapTo(HashSet()) { it.name }
        val dir = File("$dataDir/d/raw/${r.id}")
        val newList = dir.listFiles()?.filter { it.isFile && !it.name.startsWith(".") && !have.contains(it.name) }?.map { f ->
            val p = PhotoModel(r, f.name, dataDir)
            r.saved[f.name]?.let { s ->
                p.rot = s.rot; p.snap = s.snap; p.framing = s.framing; p.versions = s.versions; p.filmLab = s.filmLab
            }
            val jpg = File("${p.src.cache}.jpg")
            if (jpg.exists()) {
                p.thumbComing = true
                scope.launch {
                    val bm = withContext(Dispatchers.IO) { runCatching { BitmapFactory.decodeFile(jpg.path) }.getOrNull() }
                    p.thumbComing = false
                    if (p.thumb == null) p.thumb = bm
                }
            }
            p.done = p.snap?.let(::isConvertedSnap) ?: false
            p.judge()
            p
        } ?: emptyList()
        if (newList.isNotEmpty()) {
            val combined = (r.photos + newList).sortedWith { a, b -> compareNames(a.name, b.name) }
            r.photos.clear(); r.photos.addAll(combined)
            for (p in newList) {
                r.removed.remove(p.name)?.let { t -> r.saved[p.name] = SavedEdit(updatedAt = t + 1); r.turned.remove(p.name) } // imported again
            }
        }
        tallyGhosts(r)
        return newList
    }

    fun tallyGhosts(r: RollModel) {
        val here = r.photos.mapTo(HashSet()) { it.name }
        val list = r.saved.keys.filter { !here.contains(it) }.sortedWith(::compareNames)
        if (r.ghosts.toList() != list) {
            if (list.any { !r.previews.containsKey(it) }) r.previewsTried = false
            r.ghosts.clear(); r.ghosts.addAll(list)
        }
        sortFilms(r)
    }

    private fun loadInitialLocalThumbs() {
        for (r in rolls) if (r.photos.any { it.thumb == null && !it.thumbComing }) loadLocalPhotos(r)
    }

    fun openRoll(r: RollModel) {
        if (phase != AppPhase.Ready) return
        r.opened = true
        fetchCalibration(r)
        loadLocalPhotos(r)
        if (r.ghosts.any { !r.previews.containsKey(it) }) scope.launch { fetchPreviews(r) }
    }

    fun loadLocalPhotos(r: RollModel) {
        for (p in r.photos) if (p.shot == null && p.failed == null) loadPhoto(p)
    }

    private fun loadPhoto(p: PhotoModel) {
        val eng = engine ?: return
        if (!inFlightLoad.add(p.id)) return
        p.roll.coming++
        val fresh = p.snap == null; val before = p.snap; val turned = p.rot
        scope.launch {
            try {
                val s = eng.add(p.src, if (fresh && p.roll.seen[p.name]?.look == null) null else p.rot, p.snap)
                if (p.roll.gone || !p.roll.photos.contains(p)) {
                    eng.remove(s.id)
                } else {
                    val newer = p.snap != before || (!fresh && p.rot != turned)
                    p.shot = s
                    if (!newer) p.rot = s.rot
                    byId[s.id] = p
                    val early = earlySettings.remove(s.id)
                    if (early != null) applySettingsFromPlugin(p, early) else redrawThumb(p)
                    if (newer && p.snap != null) {
                        runCatching { eng.restoreEdit(s.id, p.snap!!, p.rot) }
                        redrawThumb(p)
                    } else {
                        baselinePhoto(p, s.id, before)
                    }
                }
            } catch (e: Throwable) {
                val msg = e.message ?: "Could not open photo"
                p.failed = msg
                say("${p.name}: $msg")
            } finally {
                inFlightLoad.remove(p.id)
                p.roll.coming = (p.roll.coming - 1).coerceAtLeast(0)
                if (p.roll.coming == 0 && !p.roll.gone) { upright(p.roll); study(p.roll) }
            }
        }
    }

    private suspend fun baselinePhoto(p: PhotoModel, id: Int, before: String?) {
        val eng = engine ?: return
        val snap = eng.snap(listOf(id))[id]
        if (p.roll.gone) return
        if (snap != null && p.snap == before) {
            p.snap = snap
            val oldTs = p.roll.saved[p.name]?.updatedAt ?: 1L
            p.roll.saved[p.name] = SavedEdit(p.rot, snap, p.framing, p.versions, p.filmLab, max(1L, oldTs))
        }
        if (snap == null || (before == null && p.snap == snap)) keepPhoto(p)
    }

    /** Pixel 6 Pro 12 GB RAM superpower: predictively pre-decode neighbor frames N-2..N+2 into GPU VRAM! */
    fun prefetchNeighbors(photo: PhotoModel) {
        val radius = hw.neighborPrefetchRadius
        if (radius <= 0) return
        val list = photo.roll.photos
        val idx = list.indexOf(photo)
        if (idx < 0) return
        val eng = engine ?: return
        val targets = (1..radius).flatMap { d -> listOfNotNull(list.getOrNull(idx + d), list.getOrNull(idx - d)) }
        scope.launch(Dispatchers.IO) {
            for (q in targets) {
                if (q.shot == null || q.roll.gone) continue
                runCatching {
                    val marks = DustMarks.text(q.settings)
                    val pic = eng.pixelsBig(q.src, marks)
                    withContext(Dispatchers.Main) { if (marks == DustMarks.text(q.settings)) onGpuUpload?.invoke(q.id, pic, 2, marks) else pic.close() }
                }
            }
        }
    }

    fun planFor(p: PhotoModel): DevelopPlan? {
        p.cachedPlan?.let { (ver, pl) -> if (ver == p.version) return pl }
        val h = p.shot ?: return null
        val u = lookId(p.settings)
        if (u.isNotEmpty() && !looksCache.containsKey(u)) {
            looksCache[u] = null
            val stCopy = JSONObject(p.settings.toString())
            scope.launch {
                val l = engine?.lookFor(stCopy)
                looksCache[u] = l
                for (q in byId.values) if (lookId(q.settings) == u) { q.cachedPlan = null; q.version++; redrawThumb(q) }
                gpuRedrawTick++
            }
        }
        val pl = DevelopPlan(h.profile, h.neutral, p.settings, looksCache[u])
        h.thumb?.let { pl.finish = pl.film?.finish(it, cropBox(p.settings), h.w) }
        p.cachedPlan = Pair(p.version, pl)
        return pl
    }

    fun redrawThumb(p: PhotoModel) {
        p.judge()
        if (p.dirty || p.shot?.thumb == null) return
        p.dirty = true
        scope.launch {
            delay(if (!editingFilm) 20L else 300L)
            p.dirty = false
            val shot = p.shot ?: return@launch
            val pic = shot.thumb ?: return@launch
            val plan = planFor(p) ?: return@launch
            // until you change light or colour yourself, the grids show the automatic print
            val own = p.own
            val print = p.roll.seen[p.name]?.print
            val b = cropBox(p.settings)
            val rot = p.rot
            val live = editingFilm
            val ver = p.version
            val shouldUpload = !live && own && canSync && p.thumbUploadedVersion != ver
            val (bmp, jpeg) = withContext(Dispatchers.Default) {
                val px = if (own) renderPic(pic, plan, b, null, ColorSpaceMode.SRGB, stride = 4)
                else automaticPicture(pic, plan, shot, print, b, engine?.filmEdge(p.src.cache))
                var bm = Bitmap.createBitmap(px.w, px.h, Bitmap.Config.ARGB_8888)
                bm.copyPixelsFromBuffer(ByteBuffer.wrap(px.data))
                if ((rot and 3) != 0) {
                    val mat = Matrix().apply { postRotate(((rot and 3) * 90).toFloat()) }
                    val rbm = Bitmap.createBitmap(bm, 0, 0, bm.width, bm.height, mat, true)
                    bm.recycle(); bm = rbm
                }
                val jpg = if (!live) {
                    ByteArrayOutputStream().also { bm.compress(Bitmap.CompressFormat.JPEG, 82, it) }.toByteArray()
                } else null
                if (jpg != null) runCatching { File("${p.src.cache}.jpg").apply { parentFile?.mkdirs(); writeBytes(jpg) } }
                Pair(bm, jpg)
            }
            p.thumb = bmp
            if (shouldUpload && jpeg != null && !p.roll.gone) {
                p.thumbUploadedVersion = ver
                p.roll.previews[p.name] = SyncClient.Preview(jpeg, null, rot)
                scope.launch { SyncClient.uploadThumb(p.roll.id, p.name, jpeg, rot) }
            }
        }
    }

    // ---- Edits: Crop, Rotate, Border WB, Built-in Film Lab, Negative Lab Pro, Versions ----
    fun preparePhotos(list: List<PhotoModel>, patch: JSONObject) {
        val ids = list.mapNotNull { it.eid }
        for (p in list) {
            val next = JSONObject(p.settings.toString())
            for (k in patch.keys()) next.put(k, patch.opt(k))
            p.settings = next
            p.version++
            p.cachedPlan = null
            redrawThumb(p)
        }
        engine?.prepare(ids, patch)
        gpuRedrawTick++
        list.forEach(::keepPhoto)
    }

    fun rotatePhotos(list: List<PhotoModel>) {
        for (p in list) {
            p.rot = (p.rot + 1) and 3
            p.roll.turned[p.name] = true
            p.eid?.let { engine?.rotate(it, p.rot) }
            redrawThumb(p)
            keepPhoto(p)
        }
        // the photos next to these learn from it
        for (r in list.map { it.roll }.distinct()) upright(r)
        gpuRedrawTick++
    }

    fun pickBorderWhiteBalance(p: PhotoModel, x: Double, y: Double, allRoll: Boolean) {
        val id = p.eid ?: return
        scope.launch {
            runCatching { engine!!.pickWhite(id, x, y) }
                .onSuccess { wb ->
                    val targets = if (allRoll) p.roll.photos.filter { it.shot != null } else listOf(p)
                    preparePhotos(targets, wb)
                    say("White balance ${wb.optDouble("Temperature").toInt()} K, tint ${wb.optDouble("Tint").toInt()}" +
                        if (targets.size > 1) " (${targets.size} photos)" else "")
                }
                .onFailure { say(it.message ?: "Border sample failed") }
        }
    }

    fun startConvert(list: List<PhotoModel>, active: PhotoModel) {
        val ready = list.filter { it.eid != null }
        val actId = active.eid ?: return
        if (ready.isEmpty() || plugBusy || editingFilm) return
        if (engineMode == ConversionEngine.BUILTIN || !pluginReady) {
            startFilmLab(ready, active)
            return
        }
        convertSet = ready
        plugBusy = true
        plugProgress = "Opening Negative Lab Pro…"
        scope.launch {
            engine?.select(ready.mapNotNull { it.eid }, actId)
            engine?.menu("NegativeV3.lua")
        }
    }

    fun startFilmLab(list: List<PhotoModel>, active: PhotoModel) {
        val ready = list.filter { it.eid != null }
        if (ready.isEmpty()) return
        convertSet = ready
        val session = FilmLabSession(ready)
        filmLabSession = session
        forgetSteps()
        plugBusy = true
        plugProgress = if (ready.size > 1) "Reading ${ready.size} negatives…" else "Reading the negative…"
        scope.launch {
            try {
                for (p in ready) {
                    if (filmLabSession !== session) return@launch
                    val id = p.eid ?: continue
                    var recipe = p.filmLab ?: FilmLab.Recipe()
                    if (recipe.analysis == null) {
                        val analysis = runCatching { engine!!.analyzeNegative(id, recipe.borderBuffer) }
                            .onFailure { say("${p.name}: ${it.message}") }.getOrNull() ?: continue
                        recipe = recipe.copy(analysis = analysis)
                    }
                    // an edit made before Film Lab 2 stays as it was until the user switches it
                    if (p.filmLab == null) p.filmLab = recipe else updateFilmLab(p, recipe)
                }
                learnFilm(ready.filter { session.backups[it.id]?.second == null && it.filmLab != null })
                if (currentPhoto == null || !ready.contains(currentPhoto)) currentPhoto = active
            } finally {
                plugBusy = false
                plugProgress = ""
            }
        }
    }

    /**
     * Film Lab 2: learn the film from these photos and their neighbours, and give each of these its print.
     * Sliders already set on a photo are kept.
     */
    suspend fun learnFilm(list: List<PhotoModel>) {
        val session = filmLabSession ?: return
        val roll = list.firstOrNull()?.roll ?: return
        val parts = roll.films.flatMap { part -> part.names.map { it to part.id } }.toMap()
        val groups = list.groupBy { parts[it.name] }
        if (groups.size > 1) {
            for (group in groups.values) { if (filmLabSession !== session) return; learnFilm(group) }
            return
        }
        val section = groups.keys.first()
        val want = list.mapTo(HashSet()) { it.id }
        val use = roll.photos.filter { it.eid != null && parts[it.name] == section }.sortedWith { a, b -> compareNames(a.name, b.name) }
        val scans = ArrayList<ByteArray>(); val cameras = ArrayList<Int>(); val times = ArrayList<Double>(); val from = ArrayList<PhotoModel>()
        for ((k, p) in use.withIndex()) {
            if (filmLabSession !== session) return
            val id = p.eid ?: continue
            plugProgress = "Learning the film, photo ${k + 1} of ${use.size}…"
            runCatching { Pair(engine!!.scanFilm(id), engine!!.scanTime(id)) }
                .onSuccess { (s, t) -> scans.add(s.first); cameras.add(s.second); times.add(t); from.add(p) }
                .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it; if (p.id in want) say("${p.name}: ${it.message}") }
        }
        if (scans.isEmpty()) return
        // a few photos alone say little about the film: remember the films learned before
        val library = if (scans.size <= 6) roll.films.find { it.id == section }?.names?.mapNotNull { roll.seen[it]?.print }.orEmpty() else emptyList()
        val prints = runCatching { withContext(Dispatchers.Default) { FilmPrint.learn(scans, cameras, FilmPrint.films(library), times) } }
            .onFailure { say(it.message ?: "The film could not be measured") }.getOrNull() ?: return
        if (filmLabSession !== session) return
        for ((p, fresh) in from.zip(prints)) {
            if (p.id !in want) continue
            val recipe = p.filmLab ?: FilmLab.Recipe()
            var q = fresh
            FilmPrint.parse(recipe.print)?.let { q = q.withLookOf(it) }
            q = q.withBw(recipe.filmType == FilmLab.FilmType.BW)
            updateFilmLab(p, recipe.copy(print = q.text))
        }
    }

    /** The user tapped something that should be grey. */
    fun pickGrey(p: PhotoModel, x: Double, y: Double) {
        val id = p.eid ?: return
        scope.launch {
            runCatching { engine!!.filmColour(id, x, y) }
                .onSuccess { c ->
                    val recipe = p.filmLab ?: return@onSuccess
                    val q = FilmPrint.parse(recipe.print) ?: return@onSuccess
                    updateFilmLab(p, recipe.copy(print = q.withGrey(c).text))
                }
                .onFailure { say(it.message ?: "That spot could not be read") }
        }
    }

    /** A tap with the dust tool. perDp: how much of the picture's width one dp of the screen covers. */
    fun tapDust(p: PhotoModel, atX: Double, atY: Double, perDp: Double) {
        val tool = dustTool ?: return
        val shot = p.shot ?: return
        if (shot.w <= 0 || perDp <= 0) return
        val marks = DustMarks.of(p.settings)
        val x = atX.coerceIn(0.0, 1.0); val y = atY.coerceIn(0.0, 1.0)
        val from = hairFrom
        val hit = if (from == null) marks.hit(x, y, shot.h.toDouble() / shot.w) else -1
        if (hit >= 0) { setDust(p, DustMarks(marks.list.filterIndexed { i, _ -> i != hit })); return }
        if (tool == DustTool.HAIR && from == null) { hairFrom = Pair(x, y); return }
        hairFrom = null
        if (marks.list.size >= DustMarks.MOST) { say("One photo can have ${DustMarks.MOST} marks"); return }
        val (x0, y0) = from ?: Pair(x, y)
        setDust(p, DustMarks(marks.list + DustMarks.Mark(x0, y0, x, y, minOf(DustMarks.WIDEST, dustSize * perDp))))
    }

    fun setDust(p: PhotoModel, marks: DustMarks) {
        val next = JSONObject(p.settings.toString())
        marks.write(next)
        p.settings = next
        p.version++
        p.cachedPlan = null
        redrawThumb(p)
        if (currentPhoto === p) gpuRedrawTick++
        sendSoon(p)
    }

    // ---- Undo, while Film Lab is open ----
    private val past = mutableStateMapOf<String, List<FilmLab.Recipe>>()
    private val next = mutableStateMapOf<String, List<FilmLab.Recipe>>()
    private var lastChange = Pair("", 0L)
    fun canUndo(p: PhotoModel) = !past[p.id].isNullOrEmpty()
    fun canRedo(p: PhotoModel) = !next[p.id].isNullOrEmpty()
    private fun forgetSteps() { past.clear(); next.clear(); lastChange = Pair("", 0L); lightAt = null; showClipping = false }

    /** One step per movement of a slider: changes that follow each other quickly are one. */
    private fun remember(p: PhotoModel, before: FilmLab.Recipe?, after: FilmLab.Recipe) {
        if (filmLabSession == null || before == null || before == after || (before.print == null && after.print != null)) return
        val now = android.os.SystemClock.uptimeMillis()
        val same = lastChange.first == p.id && now - lastChange.second < 600
        lastChange = Pair(p.id, now)
        if (same && canUndo(p)) return
        past[p.id] = (past[p.id].orEmpty() + before).takeLast(60)
        next.remove(p.id)
    }

    fun undoFilmLab(p: PhotoModel) {
        val r = past[p.id]?.lastOrNull() ?: return; val now = p.filmLab ?: return
        past[p.id] = past[p.id].orEmpty().dropLast(1); next[p.id] = next[p.id].orEmpty() + now
        show(p, r)
    }

    fun redoFilmLab(p: PhotoModel) {
        val r = next[p.id]?.lastOrNull() ?: return; val now = p.filmLab ?: return
        next[p.id] = next[p.id].orEmpty().dropLast(1); past[p.id] = past[p.id].orEmpty() + now
        show(p, r)
    }

    private fun show(p: PhotoModel, r: FilmLab.Recipe) {
        val n = FilmPrint.parse(r.print)?.tools?.lights?.size ?: 0
        lightAt?.let { if (it >= n) lightAt = null }
        lastChange = Pair("", 0L)
        updateFilmLab(p, r, step = false)
    }

    fun updateFilmLab(p: PhotoModel, recipe: FilmLab.Recipe, step: Boolean = true) {
        if (step) remember(p, p.filmLab, recipe)
        p.filmLab = recipe
        val dev = FilmLab.developSettings(recipe)
        if (dev.length() == 0) return
        val next = JSONObject(p.settings.toString())
        for (k in dev.keys()) next.put(k, dev.opt(k))
        val print = FilmPrint.parse(recipe.print)
        // "" rather than nothing: the plug-in side only ever adds keys
        if (print != null) print.write(next) else if (next.has(FilmPrint.KEY)) next.put(FilmPrint.KEY, "")
        p.settings = next
        p.version++
        p.cachedPlan = null
        p.done = isConvertedCurve(flatCurve(next.optJSONArray("ToneCurvePV2012Red")))
        redrawThumb(p)
        if (currentPhoto === p) gpuRedrawTick++
        sendSoon(p)
    }

    // Edits on the way: the other devices see a photo change before Apply
    private val unsent = LinkedHashSet<PhotoModel>()
    /** How a photo was before the first unfinished edit was sent, for Cancel. */
    private val original = HashMap<String, String>()

    /** Waits until the sliders rest, so nothing extra happens while a finger moves. */
    private fun sendSoon(p: PhotoModel) {
        if (filmLabSession == null || !canSync || p.roll.gone || p.roll.id == "selftest" || p.roll.id == "synctest") return
        unsent.add(p)
        midEditJob?.cancel()
        midEditJob = scope.launch {
            delay(650L)
            midEditJob = null // from here on it finishes, also when the next edit arrives
            sendUnfinished()
        }
    }

    private suspend fun sendUnfinished() {
        val session = filmLabSession ?: return
        val eng = engine ?: return
        val list = unsent.filter { it.eid != null && !it.roll.gone && session.backups.containsKey(it.id) }
        unsent.clear()
        // the engine gets the settings too, so what is sent is the whole edit and an export there looks the same
        val before = eng.snap(list.filter { it.id !in original }.mapNotNull { it.eid })
        if (filmLabSession !== session) return
        for (p in list) if (p.id !in original) before[p.eid]?.let { original[p.id] = it }
        val ready = list.filter { it.id in original }
        for (p in ready) p.eid?.let { eng.prepare(listOf(it), p.settings) }
        val after = eng.snap(ready.mapNotNull { it.eid })
        if (filmLabSession !== session) return
        val touched = LinkedHashMap<RollModel, MutableList<String>>()
        for (p in ready) {
            val r = p.roll
            val snap = after[p.eid] ?: continue
            if (r.gone) continue
            val stamp = max(System.currentTimeMillis(), (r.saved[p.name]?.updatedAt ?: 0L) + 1L)
            p.snap = snap
            r.saved[p.name] = SavedEdit(p.rot, snap, p.framing, p.versions, p.filmLab, stamp)
            r.updatedAt = max(r.updatedAt, stamp)
            touched.getOrPut(r) { mutableListOf() }.add(p.name)
        }
        for ((r, names) in touched) { writeLocalMetadata(r); pushPhotos(r, names) }
    }

    fun copyCurrentFilmLook(p: PhotoModel) {
        val r = p.filmLab ?: run { say("No Film Lab look to copy"); return }
        copiedFilmLook = r
        say("Copied Film Lab look")
    }

    fun pasteFilmLook(p: PhotoModel) {
        val src = copiedFilmLook ?: run { say("Copy a Film Lab look first"); return }
        val r = (p.filmLab ?: FilmLab.Recipe()).withLookFrom(src)
        updateFilmLab(p, r)
        if (filmLabSession == null) { p.eid?.let { engine?.prepare(listOf(it), p.settings) }; keepPhoto(p) }
        say("Pasted Film Lab look")
    }

    suspend fun reanalyzeFilmLab(p: PhotoModel) {
        val id = p.eid ?: return
        val r = p.filmLab ?: FilmLab.Recipe()
        runCatching { engine!!.analyzeNegative(id, r.borderBuffer) }
            .onSuccess {
                updateFilmLab(p, r.copy(analysis = it))
                if (r.print != null) learnFilm(listOf(p))
            }
            .onFailure { say(it.message ?: "Analysis failed") }
        plugProgress = ""
    }

    fun syncFilmLabLook(from: PhotoModel) {
        val session = filmLabSession ?: return
        val src = from.filmLab ?: return
        for (p in session.photos) {
            if (p === from) continue
            val r = (p.filmLab ?: FilmLab.Recipe()).withLookFrom(src)
            updateFilmLab(p, r)
        }
        say("Synced Film Lab look to ${session.photos.size} photos")
    }

    /** Photos converted with an earlier version move to the new colours: all that are open in Film Lab, sliders kept. */
    fun renewFilmLab() {
        val session = filmLabSession ?: return
        var n = 0
        for (p in session.photos) {
            val r = p.filmLab ?: continue
            val q = FilmPrint.parse(r.print)?.takeIf { it.old } ?: continue
            updateFilmLab(p, r.copy(print = q.renewed().text)); n++
        }
        say(if (n == 1) "New colours" else "New colours for $n photos")
    }

    /** Print this photo like the one before (-1) or after (1) it on the roll. */
    fun matchFilmLab(p: PhotoModel, step: Int) {
        val r = p.filmLab ?: return
        val q = FilmPrint.parse(r.print) ?: return
        val i = p.roll.photos.indexOf(p)
        val o = if (i < 0) null else FilmPrint.parse(p.roll.photos.getOrNull(i + step)?.filmLab?.print)
        if (o == null) { say("The photo ${if (step < 0) "before" else "after"} this one has no Film Lab 2 conversion"); return }
        val (n, same) = q.matching(o)
        updateFilmLab(p, r.copy(print = n.text, filmType = if (n.bw) FilmLab.FilmType.BW else FilmLab.FilmType.COLOR))
        say(if (same) "Matched light, exposure and look" else "Another film: matched the look only")
    }

    fun commitFilmLab() {
        val session = filmLabSession ?: return
        if (session.usedDrafts.isNotEmpty()) context.getSharedPreferences("preview-drafts", Context.MODE_PRIVATE).edit().apply {
            session.usedDrafts.forEach { remove(it) }
        }.apply()
        midEditJob?.cancel(); unsent.clear(); original.clear()
        filmLabSession = null
        greyPick = false; dustTool = null; hairFrom = null; forgetSteps()
        for (p in session.photos) {
            p.eid?.let { engine?.prepare(listOf(it), p.settings) }
            redrawThumb(p)
            keepPhoto(p)
        }
    }

    fun cancelFilmLab() {
        val session = filmLabSession ?: return
        midEditJob?.cancel(); unsent.clear()
        val sent = HashMap(original); original.clear()
        filmLabSession = null
        greyPick = false; dustTool = null; hairFrom = null; forgetSteps()
        for (p in session.photos) {
            session.backups[p.id]?.let { (sJson, rec, wasDone) ->
                p.settings = JSONObject(sJson)
                p.filmLab = rec
                p.done = wasDone
                p.version++
                p.cachedPlan = null
                redrawThumb(p)
                // the other devices already have the unfinished edit: put the engine back and send that
                val id = p.eid; val snap = sent[p.id]
                if (id != null && snap != null) scope.launch { runCatching { engine?.restoreEdit(id, snap, p.rot) }; keepPhoto(p) }
            }
        }
        gpuRedrawTick++
    }

    suspend fun saveVersion(p: PhotoModel, name: String) {
        if (editingFilm) error("Finish editing before saving a version.")
        val id = p.eid ?: error("Photo not loaded")
        val snap = engine?.snap(listOf(id))?.get(id) ?: error("Could not snapshot edit")
        p.versions = p.versions + EditVersion(
            name = name.trim().take(60),
            snap = snap,
            settings = p.settings.toString(),
            rotation = p.rot,
            framing = p.framing,
            filmLab = p.filmLab
        )
        keepPhoto(p)
        saveRollNow(p.roll)
    }

    suspend fun restoreVersion(v: EditVersion, p: PhotoModel) {
        if (editingFilm) error("Finish editing first.")
        val id = p.eid ?: error("Photo not loaded")
        engine?.restoreEdit(id, v.snap, v.rotation)
        p.rot = v.rotation
        p.framing = v.framing
        p.filmLab = v.filmLab
        runCatching { JSONObject(v.settings) }.getOrNull()?.let {
            p.settings = it; p.version++; p.cachedPlan = null
        }
        redrawThumb(p)
        gpuRedrawTick++
        keepPhoto(p)
        saveRollNow(p.roll)
    }

    fun deleteVersion(p: PhotoModel, v: EditVersion) {
        p.versions = p.versions.filter { it.id != v.id }
        keepPhoto(p)
    }

    fun saveSliderPresets(list: List<SliderPreset>) {
        val prevIds = sliderPresets.map { it.id }.toSet()
        val nextIds = list.map { it.id }.toSet()
        val now = System.currentTimeMillis()
        val ed = prefs.edit()
        for (removed in prevIds - nextIds) ed.putLong("prefTs.preset.$removed", now).putBoolean("prefDel.preset.$removed", true)
        for (p in list) ed.putLong("prefTs.preset.${p.id}", now).remove("prefDel.preset.${p.id}")
        sliderPresets = list
        val arr = JSONArray().apply { list.forEach { put(it.toJson()) } }
        ed.putString("editor.sliderPresets", arr.toString()).apply()
        syncNow()
    }

    private fun loadSliderPresets(): List<SliderPreset> {
        val raw = prefs.getString("editor.sliderPresets", null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.let(SliderPreset::fromJson) }
        }.getOrDefault(emptyList())
    }

    // ---- Persistence & Two-Way Sync with Mini PC ----
    fun keepPhoto(p: PhotoModel) {
        if (p.roll.gone) return
        changedPhotos.add(p)
        val r = p.roll
        if (saveJobs.containsKey(r.id)) return
        saveJobs[r.id] = scope.launch {
            while (editingFilm) delay(500)
            delay(700)
            saveJobs.remove(r.id)
            saveRollNow(r)
        }
    }

    suspend fun saveRollNow(r: RollModel) {
        if (r.gone) return
        val pending = changedPhotos.filter { it.roll === r && it.eid != null }
        changedPhotos.removeAll(pending.toSet())
        val snaps = engine?.snap(pending.mapNotNull { it.eid }) ?: emptyMap()
        if (r.gone) return
        val now = System.currentTimeMillis()
        var touched = false
        for (p in pending) {
            if (!r.photos.contains(p)) continue
            val t = snaps[p.eid] ?: continue
            val old = r.saved[p.name]
            if (old != null && old.snap == t && old.rot == p.rot && old.framing == p.framing &&
                old.versions.map { it.id } == p.versions.map { it.id } && old.filmLab == p.filmLab
            ) continue
            val stamp = max(now, (old?.updatedAt ?: 0L) + 1L)
            p.snap = t
            r.saved[p.name] = SavedEdit(p.rot, t, p.framing, p.versions, p.filmLab, stamp)
            r.updatedAt = max(r.updatedAt, stamp)
            touched = true
        }
        writeLocalMetadata(r)
        if (touched) pushRollToServer(r)
    }

    fun writeLocalMetadata(r: RollModel) {
        if (r.gone) return
        val po = JSONObject()
        for (k in r.saved.keys.sorted()) {
            val v = r.saved[k] ?: continue
            val entry = JSONObject().apply {
                put("rot", v.rot)
                put("turned", r.turned.containsKey(k))
                put("snap", v.snap ?: JSONObject.NULL)
                put("angle", v.framing.angle)
                put("stretch", v.framing.stretch)
                put("updatedAt", v.updatedAt)
                if (v.versions.isNotEmpty()) put("versions", EditVersion.listToJsonString(v.versions))
                if (v.filmLab != null) put("filmLab", v.filmLab.toJson().toString())
            }
            r.seen[k]?.write(entry)
            po.put(k, entry)
        }
        for ((k, t) in r.removed) po.put(k, JSONObject().put("deletedAt", t).put("updatedAt", t))
        val root = JSONObject().apply {
            put("id", r.id); put("name", r.name)
            put("nameUpdatedAt", r.nameUpdatedAt); put("updatedAt", r.updatedAt)
            put("films", r.filmNamesJson()); put("filmsUpdatedAt", r.filmNamesAt)
            put("photos", po)
        }
        val f = File("$dataDir/d/s/${r.id}.json")
        f.parentFile?.mkdirs()
        val tmp = File("${f.path}.tmp")
        tmp.writeText(root.toString())
        tmp.renameTo(f)
    }

    fun renameRoll(r: RollModel, newName: String) {
        val t = newName.trim().take(60)
        if (t.isEmpty()) return
        r.name = t
        r.nameUpdatedAt = max(r.nameUpdatedAt + 1L, System.currentTimeMillis())
        r.updatedAt = max(r.updatedAt, r.nameUpdatedAt)
        writeLocalMetadata(r)
        pushRollToServer(r)
    }

    fun deleteRollEverywhere(r: RollModel) {
        val id = r.id
        if (serverAddress.isNotEmpty()) {
            deletedRolls[id] = max(System.currentTimeMillis(), r.updatedAt)
            persistDeletedRolls()
        }
        deleteRollLocal(r)
        if (canSync) {
            scope.launch {
                val res = runCatching { SyncClient.request("POST", "/sync/delete?id=${urlEnc(id)}", ByteArray(0)) }.getOrNull()
                if (res?.first != 200) say("Deleted here; other devices will follow at next sync.")
            }
        }
    }

    fun deleteRollLocal(r: RollModel) {
        pauseDownloads(r)
        r.gone = true
        if (activeRoll === r) activeRoll = null
        if (reportRoll === r) reportRoll = null
        if (currentPhoto?.roll === r) currentPhoto = null
        for (p in r.photos) {
            p.eid?.let { engine?.remove(it); byId.remove(it) }
            onGpuDrop?.invoke(p.id)
        }
        rolls.remove(r)
        listOf("s/${r.id}.json", "raw/${r.id}", "c/${r.id}", "out/${r.id}", "p/${r.id}-v2.json", "p/${r.id}-v3.json", "r/${r.id}.json")
            .forEach { File("$dataDir/d/$it").deleteRecursively() }
    }

    fun removeDownloadsOnly(r: RollModel) {
        pauseDownloads(r)
        for (p in r.photos.toList()) {
            if (r.cloud[p.name] == true && r.saved.containsKey(p.name) && !changedPhotos.contains(p)) {
                discardPhotoLocal(p)
            }
        }
        SyncClient.clearParts(File("$dataDir/d/raw/${r.id}"), all = true)
        tallyGhosts(r)
        writeLocalMetadata(r)
        if (r.ghosts.any { !r.previews.containsKey(it) }) scope.launch { fetchPreviews(r) }
    }

    fun discardPhotoLocal(p: PhotoModel) {
        val r = p.roll
        if (currentPhoto === p) currentPhoto = r.photos.firstOrNull { it !== p }
        p.eid?.let { engine?.remove(it); byId.remove(it) }
        changedPhotos.remove(p)
        r.photos.remove(p)
        onGpuDrop?.invoke(p.id)
        File(p.src.file).delete()
        listOf("json", "s", "t", "jpg", "film1", "film2").forEach { File("${p.src.cache}.$it").delete() }
    }

    fun removePhotoEverywhere(p: PhotoModel) {
        val r = p.roll
        if (r.photos.size <= 1 && r.ghosts.isEmpty()) { deleteRollEverywhere(r); return }
        discardPhotoLocal(p)
        val ts = max(System.currentTimeMillis(), (r.saved[p.name]?.updatedAt ?: 0L) + 1L)
        r.removed[p.name] = ts
        r.saved.remove(p.name)
        r.updatedAt = ts
        tallyGhosts(r)
        writeLocalMetadata(r)
        pushRollToServer(r)
    }

    fun pushRollToServer(r: RollModel) {
        if (!canSync || r.gone) return
        if (r.uploadJob?.isActive == true) { r.uploadAgain = true; return }
        r.uploadJob = scope.launch {
            do {
                r.uploadAgain = false
                if (r.gone || !canSync) break
                runCatching {
                    val payload = buildRollSyncPayload(r).toString().toByteArray(Charsets.UTF_8)
                    val (code, data) = SyncClient.request("POST", "/sync/roll?id=${urlEnc(r.id)}", payload)
                    if (code == 200 && !r.gone) {
                        online = true
                        applyMergedRoll(r, JSONObject(String(data, Charsets.UTF_8)))
                        for (photo in r.photos.toList()) {
                            if (r.cloud[photo.name] == true || r.gone || !canSync || r.uploadAgain || serverFull) continue
                            SyncClient.uploadRaw(r.id, photo.name, File(photo.src.file))
                            r.cloud[photo.name] = true
                        }
                    }
                }.onFailure { if (it is SyncClient.DiskFull) { serverFull = true; syncIssue = it.message } }
            } while (r.uploadAgain)
        }
    }

    /** Just these photos, for edits that are still going on: small and quick, also on a long roll. What fails goes with the next full push. */
    private suspend fun pushPhotos(r: RollModel, names: List<String>) {
        if (!canSync || r.gone || names.isEmpty()) return
        val to = serverAddress
        runCatching {
            val (code, data) = SyncClient.request("POST", "/sync/roll?id=${urlEnc(r.id)}&part=1", buildRollSyncPayload(r, names).toString().toByteArray(Charsets.UTF_8))
            // a mini PC from before 3.6 answers with the whole roll, which is fine too
            if (code == 200 && !r.gone && serverAddress == to) applyMergedRoll(r, JSONObject(String(data, Charsets.UTF_8)))
        }
    }

    private fun buildRollSyncPayload(r: RollModel, only: List<String>? = null): JSONObject {
        val po = JSONObject()
        val names = only ?: (r.saved.keys + r.photos.map { it.name }).sorted()
        for (name in names) {
            val v = r.saved[name]
            val e = JSONObject().apply {
                put("rot", v?.rot ?: 0)
                put("turned", r.turned.containsKey(name))
                put("snap", v?.snap ?: JSONObject.NULL)
                put("angle", v?.framing?.angle ?: 0.0)
                put("stretch", v?.framing?.stretch ?: 0.0)
                put("updatedAt", v?.updatedAt ?: 0L)
                put("versions", if (!v?.versions.isNullOrEmpty()) EditVersion.listToJsonString(v!!.versions) else JSONObject.NULL)
                put("filmLab", if (v?.filmLab != null) v.filmLab.toJson().toString() else JSONObject.NULL)
            }
            po.put(name, e)
        }
        if (only == null) for ((name, t) in r.removed) po.put(name, JSONObject().put("deletedAt", t).put("updatedAt", t))
        return JSONObject().apply {
            put("id", r.id); put("name", r.name)
            put("updatedAt", max(r.updatedAt, 1L)); put("nameUpdatedAt", r.nameUpdatedAt)
            put("films", r.filmNamesJson()); put("filmsUpdatedAt", r.filmNamesAt)
            put("photos", po)
        }
    }

    fun syncNow(verbose: Boolean = false) {
        scope.launch { syncAll(verbose) }
    }

    suspend fun syncAll(verbose: Boolean = false): Boolean {
        if (!canSync || syncingRolls) return false
        syncingRolls = true
        syncIssue = null
        serverFull = false
        var again = false
        return try {
            for (r in changedPhotos.map { it.roll }.distinct()) saveRollNow(r)
            val here = serverAddress
            val answer = runCatching { SyncClient.request("GET", "/sync/rolls") }
            val arr = answer.getOrNull()?.takeIf { it.first == 200 }?.let { runCatching { JSONObject(String(it.second, Charsets.UTF_8)).optJSONArray("rolls") }.getOrNull() }
            if (arr == null) {
                online = false
                // the permanent address may work when this one does not
                if (tryHome()) { again = true; return false }
                if (serverAddress != here || !canSync) return false
                throw Exception(explainLost(answer.exceptionOrNull(), answer.getOrNull()?.first ?: 0, here, networkUp()).also { lost = it })
            }
            online = true
            lost = null
            val remoteIds = HashSet<String>()
            for (i in 0 until arr.length()) {
                val item = arr.optJSONObject(i) ?: continue
                val id = item.optString("id", "").takeIf { it.isNotEmpty() && it != "selftest" && it != "synctest" } ?: continue
                remoteIds.add(id)
                val local = rolls.firstOrNull { it.id == id }
                val delTs = item.optLong("deletedAt", 0L)
                if (delTs > 0L) {
                    deletedRolls.remove(id); persistDeletedRolls()
                    if (local != null && delTs >= local.updatedAt && local.photos.none { changedPhotos.contains(it) }) {
                        deleteRollLocal(local)
                    }
                    continue
                }
                val localDel = deletedRolls[id]
                if (localDel != null) {
                    if (item.optLong("updatedAt", 0L) <= localDel) {
                        runCatching { SyncClient.request("POST", "/sync/delete?id=${urlEnc(id)}", ByteArray(0)) }
                        continue
                    }
                    deletedRolls.remove(id); persistDeletedRolls()
                }
                if (local != null) {
                    applyMergedRoll(local, item)
                } else {
                    val r = RollModel(id, item.optString("name", id))
                    applyMergedRoll(r, item)
                    rolls.add(r)
                    writeLocalMetadata(r)
                }
            }
            sortRolls()
            for (r in rolls.toList()) {
                if (r.ghosts.any { !r.previews.containsKey(it) } && !r.previewsTried) fetchPreviews(r)
            }
            for (r in rolls.toList()) {
                if (!r.gone && (!remoteIds.contains(r.id) || r.photos.any { r.cloud[it.name] != true })) {
                    pushRollToServer(r)
                }
            }
            syncPreferences()
            lastSyncMs = System.currentTimeMillis()
            learnHome()
            if (verbose) say("Everything is synced")
            true
        } catch (e: Throwable) {
            val msg = lost ?: "Sync did not finish. ${e.message ?: ""}"
            syncIssue = msg
            if (verbose) say(msg)
            false
        } finally {
            syncingRolls = false
            if (again) syncNow(verbose)
        }
    }

    internal fun hasPendingEdit(p: PhotoModel): Boolean =
        changedPhotos.contains(p) || (editingFilm && (currentPhoto === p || convertSet.contains(p)))

    private fun applyMergedRoll(r: RollModel, remote: JSONObject) {
        if (r.gone) return
        var changed = false
        val name = remote.optString("name", r.name)
        val nameTs = remote.optLong("nameUpdatedAt", remote.optLong("updatedAt", 0L))
        if (name.isNotEmpty() && nameTs > r.nameUpdatedAt) { r.nameUpdatedAt = nameTs; r.name = name; changed = true }
        r.updatedAt = max(r.updatedAt, remote.optLong("updatedAt", 0L))
        val po = remote.optJSONObject("photos") ?: return
        val loaded = r.photos.associateBy { it.name }
        val reloadList = ArrayList<Triple<PhotoModel, String, Int>>()
        val newCloud = HashSet<String>()
        var learned = r.takeFilmNames(remote)

        for (k in po.keys()) {
            if (k.isEmpty() || k.startsWith(".") || k.contains('/') || k.contains('\\')) continue
            val v = po.optJSONObject(k) ?: continue
            if (v.optBoolean("hasRaw", false)) newCloud.add(k)
            val sz = v.optLong("size", 0L)
            if (sz > 0L) r.sizes[k] = sz
            val ts = v.optLong("updatedAt", 0L)
            val mine = r.saved[k]
            val loadedPhoto = loaded[k]
            val knew = r.seen[k] ?: Seen(); val knows = knew.with(Seen.of(v))
            if (knows != knew) {
                r.seen[k] = knows; learned = true
                if (loadedPhoto != null && !loadedPhoto.own) redrawThumb(loadedPhoto)
            }
            if (loadedPhoto != null && hasPendingEdit(loadedPhoto)) continue
            if (v.optLong("deletedAt", 0L) > 0L) {
                if (ts > max(mine?.updatedAt ?: 0L, r.removed[k] ?: 0L)) {
                    if (loadedPhoto != null) discardPhotoLocal(loadedPhoto)
                    r.saved.remove(k); r.removed[k] = ts; changed = true
                }
                continue
            }
            val goneTs = r.removed[k]
            if (goneTs != null) {
                if (ts <= goneTs) continue
                r.removed.remove(k)
            } else if (mine != null && ts <= mine.updatedAt) continue

            val rot = v.optInt("rot", 0)
            val snap = v.optString("snap", "").takeIf { it.isNotEmpty() && !v.isNull("snap") }
            val framing = Framing(v.optDouble("angle", 0.0), v.optDouble("stretch", 0.0))
            val versions = EditVersion.listFromJsonString(v.optString("versions", ""))
            val filmLab = v.optString("filmLab", "").takeIf { it.isNotEmpty() && !v.isNull("filmLab") }
                ?.let { runCatching { FilmLab.Recipe.fromJson(JSONObject(it)) }.getOrNull() }
            r.saved[k] = SavedEdit(rot, snap, framing, versions, filmLab, ts)
            // apps from before 3.7 do not say whether you turned it: then any turn counts
            if (if (v.has("turned") && !v.isNull("turned")) v.optBoolean("turned") else rot != 0) r.turned[k] = true else r.turned.remove(k)
            changed = true
            if (loadedPhoto != null) {
                val oldRot = loadedPhoto.rot
                loadedPhoto.rot = rot; loadedPhoto.framing = framing; loadedPhoto.versions = versions; loadedPhoto.filmLab = filmLab
                if (snap != null && (snap != loadedPhoto.snap || rot != oldRot)) {
                    loadedPhoto.snap = snap
                    loadedPhoto.done = isConvertedSnap(snap)
                    if (loadedPhoto.eid != null) reloadList.add(Triple(loadedPhoto, snap, rot))
                } else {
                    redrawThumb(loadedPhoto)
                    if (currentPhoto === loadedPhoto) gpuRedrawTick++
                }
            }
        }
        if (!remote.optBoolean("partial")) r.cloud.clear() // otherwise only some photos were asked for
        newCloud.forEach { r.cloud[it] = true }
        tallyGhosts(r) // also sorts the films again
        if (changed) r.turns++
        if (learned || changed) { upright(r); writeLocalMetadata(r) }
        if (reloadList.isNotEmpty()) {
            scope.launch {
                for ((p, snap, _) in reloadList) {
                    val id = p.eid ?: continue
                    if (p.snap != snap || hasPendingEdit(p)) continue
                    runCatching { engine?.restoreEdit(id, snap, p.rot) }
                    redrawThumb(p)
                    if (currentPhoto === p) gpuRedrawTick++
                }
            }
        }
    }

    /** The mini PC tells us at once when another device changed something. */
    fun startLiveSync() {
        if (!canSync || liveSyncJob?.isActive == true) return
        val base = serverAddress
        if (!base.startsWith("http://") && !base.startsWith("https://")) return
        liveSyncJob = scope.launch {
            var wait = 1000L
            var first = true
            var missed = 0
            while (canSync && serverAddress == base) {
                val supported = try {
                    SyncClient.streamEvents(
                        onConnected = {
                            withContext(Dispatchers.Main) {
                                liveSyncConnected = true
                                wait = 1000L
                                missed = 0
                                if (!first || lost != null) { // what happened while the link was down
                                    syncNow()
                                    rolls.forEach { it.retries = 0 }
                                    resumePersistedDownloads()
                                }
                                first = false
                            }
                        },
                        onEvent = { withContext(Dispatchers.Main) { heard(it) } }
                    )
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Throwable) {
                    // the reason can change while the link is down: a network that was just going away still counts as one
                    if (e is java.io.IOException && isActive && lost != null) explainLost(e, 0, base, networkUp()).let { lost = it; syncIssue = it }
                    true
                }
                ensureActive() // a newer link may already be up
                liveSyncConnected = false
                if (supported && ++missed == 3 && lost == null) syncNow() // finds out what is wrong, and says so
                if (!supported) return@launch // a mini PC from before 3.6: the usual sync still works
                delay(wait)
                wait = (wait * 2L).coerceAtMost(30000L)
            }
        }
    }

    fun stopLiveSync() {
        liveSyncJob?.cancel()
        liveSyncJob = null
        liveSyncConnected = false
    }

    private suspend fun heard(e: JSONObject) {
        val type = e.optString("type")
        if (type == "preferences") { runCatching { syncPreferences() }; return }
        val id = e.optString("id")
        if (id.isEmpty() || id == "selftest" || id == "synctest") return
        val r = rolls.firstOrNull { it.id == id }
        when (type) {
            "roll" -> pullRoll(id, e.optJSONArray("photos")?.let { a -> (0 until a.length()).map { a.getString(it) } } ?: emptyList())
            "sensorcal" -> if (r != null) fetchCalibration(r)
        }
    }

    /** photos: only these, when the mini PC says which ones changed. */
    private suspend fun pullRoll(id: String, photos: List<String>) {
        if (!canSync) return
        val known = rolls.firstOrNull { it.id == id }
        val some = if (known == null) "" else photos.joinToString("") { "&photo=" + urlEnc(it) }
        val (code, data) = runCatching { SyncClient.request("GET", "/sync/roll?id=${urlEnc(id)}$some") }.getOrNull() ?: return
        if (code != 200) return
        val remote = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull() ?: return
        if (remote.optString("id") != id) return
        // new and deleted rolls: the full sync knows what to do
        if (known == null || remote.optLong("deletedAt", 0L) > 0L) syncAll() else { applyMergedRoll(known, remote); refreshPreviews(known) }
    }

    // Measurements of a roll
    /** Sensor dust and faulty pixels the mini PC measured. Raw files read from now on are corrected, also without a connection. */
    fun fetchCalibration(r: RollModel) {
        if (!canSync || r.id == "selftest" || r.id == "synctest") return
        scope.launch {
            runCatching {
                val (code, data) = SyncClient.request("GET", "/sync/sensorcal?id=${urlEnc(r.id)}")
                if (code != 200 || !String(data, 0, minOf(8, data.size), Charsets.UTF_8).startsWith("NRCAL 2 ")) return@launch
                val caches = r.photos.map { it.src.cache }
                withContext(Dispatchers.IO) {
                    val f = File("$dataDir/d/cal/${r.id}.cal")
                    if (f.exists() && f.readBytes().contentEquals(data)) return@withContext
                    f.parentFile?.mkdirs()
                    val tmp = File("${f.path}.tmp"); tmp.writeBytes(data); tmp.renameTo(f)
                    // small pictures made before are read again the next time the roll is loaded
                    for (c in caches) for (e in listOf(".json", ".s", ".t")) File(c + e).delete()
                }
            }
        }
    }

    // The address of the mini PC
    /** After a sync that worked: remember the permanent address, and stop using a temporary one. */
    private suspend fun learnHome() {
        val here = serverAddress
        if (!here.startsWith("https")) return
        val (code, data) = runCatching { SyncClient.request("GET", "/sync/ping") }.getOrNull() ?: return
        if (code != 200 || serverAddress != here) return
        val home = homeAddress(runCatching { JSONObject(String(data, Charsets.UTF_8)).optString("home") }.getOrNull(), here) ?: return
        prefs.edit().putString("server.home", home).apply()
        if (temporaryAddress(here) && SyncClient.answers(home) && serverAddress == here) adopt(home)
    }
    /** After a sync that failed: true when the permanent address is known, works and is in use from now on. */
    private suspend fun tryHome(): Boolean {
        val here = serverAddress
        val home = homeAddress(prefs.getString("server.home", null), here) ?: return false
        if (!SyncClient.answers(home) || serverAddress != here) return false
        adopt(home)
        return true
    }
    private fun adopt(address: String) {
        if (!NativeBridge.loaded || NativeBridge.nativeNetSet(address) == 0) return
        serverAddress = NativeBridge.nativeNetServer()
        stopLiveSync()
        startLiveSync()
        if (downloadingRolls.isEmpty()) resumePersistedDownloads()
    }

    private suspend fun syncPreferences() {
        val updates = JSONObject()
        fun addPref(key: String, value: String?) {
            val ts = prefs.getLong("prefTs.$key", 0L)
            if (ts > 0L) updates.put(key, JSONObject().put("updatedAt", ts).put("value", value ?: JSONObject.NULL))
        }
        addPref("editor.strip", if (showFilmstrip) "true" else "false")
        addPref("editor.grid", cropGrid.label)
        addPref("export", exportOptions.toJson().toString())
        for (p in sliderPresets) addPref("preset.${p.id}", p.toJson().toString())
        for ((k, v) in prefs.all) {
            if (k.startsWith("prefDel.preset.") && v == true) {
                val id = k.removePrefix("prefDel.preset.")
                addPref("preset.$id", null)
            }
        }
        val (code, data) = runCatching {
            SyncClient.request("POST", "/sync/preferences", updates.toString().toByteArray(Charsets.UTF_8))
        }.getOrNull() ?: return
        if (code != 200) return
        val remote = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull() ?: return
        val ed = prefs.edit()
        var presetsChanged = false
        val presetMap = sliderPresets.associateBy { it.id }.toMutableMap()
        for (key in remote.keys()) {
            val entry = remote.optJSONObject(key) ?: continue
            val rTs = entry.optLong("updatedAt", 0L)
            val lTs = prefs.getLong("prefTs.$key", 0L)
            if (rTs <= lTs) continue
            val valStr = if (entry.isNull("value")) null else entry.optString("value", "")
            ed.putLong("prefTs.$key", rTs)
            when {
                key == "editor.strip" && valStr != null -> {
                    showFilmstrip = valStr == "true"
                    ed.putBoolean("editor.strip", showFilmstrip)
                }
                key == "editor.grid" && valStr != null -> {
                    cropGrid = CropGrid.fromLabel(valStr)
                    ed.putString("editor.grid", cropGrid.label)
                }
                key == "export" && valStr != null -> {
                    runCatching { JSONObject(valStr) }.getOrNull()?.let { j ->
                        exportOptions = ExportOptions.fromJson(j)
                        ed.putString("export", exportOptions.toJson().toString())
                    }
                }
                key.startsWith("preset.") -> {
                    val id = key.removePrefix("preset.")
                    if (valStr == null) {
                        presetMap.remove(id)
                        ed.putBoolean("prefDel.preset.$id", true)
                    } else {
                        runCatching { SliderPreset.fromJson(JSONObject(valStr)) }.getOrNull()?.let { p ->
                            presetMap[id] = p
                            ed.remove("prefDel.preset.$id")
                        }
                    }
                    presetsChanged = true
                }
            }
        }
        if (presetsChanged) {
            sliderPresets = presetMap.values.sortedBy { it.name.lowercase() }
            ed.putString("editor.sliderPresets", JSONArray().apply { sliderPresets.forEach { put(it.toJson()) } }.toString())
        }
        ed.apply()
    }

    // ---- Small pictures of photos whose original is not here ----
    private fun previewFile(r: RollModel) = File("$dataDir/d/p/${r.id}-v3.json")

    private fun loadCachedPreviews(r: RollModel) {
        val f = previewFile(r)
        if (!f.exists()) return
        scope.launch {
            val map = withContext(Dispatchers.IO) { runCatching { SyncClient.readPreviews(JSONObject(f.readText())).first }.getOrNull() } ?: return@launch
            if (r.previews.isEmpty()) r.previews.putAll(map)
        }
    }

    /** The small pictures this device does not have yet, some at a time: the automatic print, or your own edit from another device. */
    private val connectivity = context.getSystemService(android.net.ConnectivityManager::class.java)
    var wifiOnly by mutableStateOf(prefs.getBoolean("downloads.wifiOnly", false))
        private set
    fun networkChoice(onlyWifi: Boolean, roll: RollModel) {
        prefs.edit().putBoolean("downloads.wifiOnly", onlyWifi).apply()
        wifiOnly = onlyWifi
        requestThumbnails(roll)
    }
    private fun photoNetworkAllowed(): Boolean {
        if (!wifiOnly) return true
        val manager = connectivity ?: return false
        val caps = manager.getNetworkCapabilities(manager.activeNetwork) ?: return false
        return caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) &&
            !caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR)
    }
    private fun networkUp(): Boolean = context.getSystemService(android.net.ConnectivityManager::class.java)?.activeNetwork != null
    fun requestThumbnails(r: RollModel) { scope.launch { fetchPreviews(r) } }

    suspend fun fetchPreviews(r: RollModel) {
        if (!canSync || r.gone || r.loadingPreviews) return
        r.loadingPreviews = true
        r.previewNotice = ""
        try { loadThumbnails(r) } finally {
            r.loadingPreviews = false
            if (r.ghosts.any { r.previews[it] == null }) {
                r.previewNotice = if (photoNetworkAllowed()) "Some previews unavailable. Retry from the network menu." else "Waiting for Wi-Fi"
            }
        }
    }
    private suspend fun loadThumbnails(r: RollModel) {
        var got = false
        for (round in 0 until 60) {
            if (!photoNetworkAllowed() || !canSync) break
            val have = r.previews.mapNotNull { (k, p) -> p.tag?.let { Pair(k, it) } }.toMap()
            val (list, more) = SyncClient.fetchPreviews(r.id, have) ?: break
            if (r.gone) return
            r.previewsTried = true
            if (list.isNotEmpty()) { r.previews.putAll(list); got = true }
            if (!more) break
        }
        if (!got || r.gone) return
        val all = r.previews.toMap()
        withContext(Dispatchers.IO) {
            runCatching {
                val f = previewFile(r)
                f.parentFile?.mkdirs()
                val tmp = File("${f.path}.tmp")
                tmp.writeText(SyncClient.writePreviews(all))
                tmp.renameTo(f)
                File("$dataDir/d/p/${r.id}-v2.json").delete()
            }
        }
    }

    /** Another device changed a photo, or the mini PC finished its automatic prints: soon, and once for many. */
    private fun refreshPreviews(r: RollModel) {
        r.refreshJob?.cancel()
        r.refreshJob = scope.launch {
            delay(1500L)
            if (!r.gone && r.ghosts.isNotEmpty()) fetchPreviews(r)
        }
    }

    // ---- Background RAW Downloads (Android 17 ForegroundService dataSync!) ----
    fun missingCloudNames(r: RollModel): List<String> = r.ghosts.filter { r.cloud[it] == true }
    fun missingBytes(r: RollModel): Long = missingCloudNames(r).sumOf { r.sizes[it] ?: 32_000_000L }
    fun selectedBytes(r: RollModel, names: List<String>): Long = names.sumOf { r.sizes[it] ?: 32_000_000L }

    fun fetchSelected(r: RollModel, names: List<String>) {
        if (!canSync || r.gone) return
        val local = r.photos.mapTo(HashSet()) { it.name }
        val wanted = names.distinct().filter { !local.contains(it) && r.cloud[it] == true && r.waiting[it] != true }
        if (wanted.isEmpty() && r.queue.isEmpty()) return
        r.paused = false
        if (r.downloadJob?.isActive != true) { r.downloadBatchTotal = r.waiting.size; r.downloadBatchDone = 0; r.heldDownloads = emptyList() }
        r.downloadBatchTotal += wanted.size
        for (n in wanted) { r.waiting[n] = true; r.queue.addLast(n) }
        persistDownloadQueue()
        startDownloadLoop(r)
    }

    fun fetchOriginals(r: RollModel, first: String? = null) {
        if (!canSync || r.gone) return
        r.paused = false
        if (r.downloadJob?.isActive != true) { r.downloadBatchTotal = r.waiting.size; r.downloadBatchDone = 0; r.heldDownloads = emptyList() }
        if (first != null) {
            if (r.cloud[first] != true || !r.ghosts.contains(first)) return
            if (r.waiting[first] == true) {
                if (r.queue.remove(first)) r.queue.addFirst(first)
            } else {
                r.downloadBatchTotal++
                r.waiting[first] = true
                r.queue.addFirst(first)
            }
        } else {
            val more = missingCloudNames(r).filter { r.waiting[it] != true }
            r.downloadBatchTotal += more.size
            for (n in more) { r.waiting[n] = true; r.queue.addLast(n) }
        }
        persistDownloadQueue()
        startDownloadLoop(r)
    }

    fun pauseDownloads(r: RollModel) {
        r.heldDownloads = r.waiting.keys.sorted()
        r.paused = true
        r.fractions.clear()
        r.waitingWifi = false
        r.queue.clear()
        r.waiting.clear()
        r.downloadJob?.cancel()
        r.downloadJob = null
        downloadingRolls.remove(r.id)
        persistDownloadQueue()
        refreshForegroundNotification()
    }

    fun pauseAllBackgroundWork() {
        rolls.forEach(::pauseDownloads)
        exportJob?.let { if (!it.finished) it.stopRequested = true }
    }

    private fun startDownloadLoop(r: RollModel) {
        if (r.downloadJob?.isActive == true || r.queue.isEmpty()) return
        downloadingRolls[r.id] = true
        refreshForegroundNotification()
        val folder = File("$dataDir/d/raw/${r.id}")
        r.downloadJob = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val destination = serverAddress
            var failures = 0 // in a row: one photo that works means the connection is fine again
            var full = false
            withContext(Dispatchers.IO) { SyncClient.clearParts(folder, all = false); folder.mkdirs() }
            fun ready() = !r.gone && !r.paused && canSync && serverAddress == destination && failures < 3 && !full
            fun arrived(name: String, err: Throwable?) {
                if (r.gone) return
                r.fractions.remove(name)
                when {
                    err == null -> {
                        failures = 0
                        r.retries = 0
                        syncIssue = null
                        r.waiting.remove(name)
                        r.downloadBatchDone++
                        scanRoll(r)
                        if (r.opened) loadLocalPhotos(r)
                        if (r.openNext == name) {
                            r.openNext = null
                            r.photos.firstOrNull { it.name == name }?.let { currentPhoto = it }
                        }
                    }
                    err is SyncClient.NeedsWifi -> r.queue.addFirst(name)
                    err is SyncClient.Refused -> { r.waiting.remove(name); syncIssue = err.message; say(err.message ?: "") }
                    else -> { failures++; r.queue.addLast(name); syncIssue = err.message }
                }
                persistDownloadQueue()
                refreshForegroundNotification()
            }
            try {
                kotlinx.coroutines.coroutineScope {
                    val done = kotlinx.coroutines.channels.Channel<Pair<String, Throwable?>>(kotlinx.coroutines.channels.Channel.UNLIMITED)
                    var active = 0
                    while (true) {
                        val network = photoNetworkAllowed()
                        r.waitingWifi = !network && r.queue.isNotEmpty()
                        while (network && ready() && active < 3 && r.queue.isNotEmpty()) {
                            if (folder.usableSpace in 1L..1_500_000_000L) { full = true; break }
                            val name = r.queue.removeFirst()
                            active++
                            launch(Dispatchers.IO) {
                                val job = coroutineContext[Job]
                                var last = 0L
                                val res = runCatching {
                                    SyncClient.downloadRaw(r.id, name, File(folder, name), ::photoNetworkAllowed) { bytes, size ->
                                        val now = android.os.SystemClock.elapsedRealtime()
                                        if (now - last >= 150 && size > 0L) {
                                            last = now
                                            scope.launch {
                                                if (job?.isActive == true && r.waiting[name] == true) r.fractions[name] = bytes.toFloat() / size
                                            }
                                        }
                                    }
                                }
                                done.send(Pair(name, res.exceptionOrNull()))
                            }
                        }
                        val got = done.tryReceive().getOrNull()
                        if (got != null) { active--; arrived(got.first, got.second); continue }
                        if (active == 0 && (!ready() || r.queue.isEmpty())) break
                        delay(if (active > 0) 100L else 1000L)
                    }
                }
            } finally {
                // A cancelled transfer may finish after the user has resumed a new one.
                if (r.downloadJob !== coroutineContext[Job]) return@launch
                r.fractions.clear()
                r.waitingWifi = false
                if (r.paused || r.gone || full || r.queue.isEmpty()) {
                    r.queue.clear(); r.waiting.clear(); r.downloadBatchTotal = 0; r.downloadBatchDone = 0
                }
                r.downloadJob = null
                downloadingRolls.remove(r.id)
                persistDownloadQueue()
                refreshForegroundNotification()
                if (full) { syncIssue = "This phone is almost full, so the download stopped."; say(syncIssue ?: "") }
                else if (!r.gone && !r.paused && canSync && r.queue.isNotEmpty()) {
                    if (serverAddress != destination) resumePersistedDownloads()
                    else if (failures >= 3 && r.retries < 6) {
                        // by itself again soon: after 10 seconds, 20, 40 …
                        r.retries++
                        val wait = 5000L shl r.retries
                        if (r.retries == 1) say("The connection was lost. The download goes on by itself.")
                        scope.launch { delay(wait); if (r.downloadJob == null && !r.paused && !r.gone) resumePersistedDownloads() }
                    }
                }
            }
        }
        r.downloadJob?.start()
    }

    private fun persistDownloadQueue() {
        val items = ArrayList<Pair<String, String>>()
        for (r in rolls) {
            if (r.gone || r.paused) continue
            val seen = HashSet<String>()
            for (n in r.queue) if (seen.add(n)) items.add(Pair(r.id, n))
            for (n in r.waiting.keys.sorted()) if (seen.add(n)) items.add(Pair(r.id, n))
        }
        SyncClient.saveQueue(dataDir, items)
    }

    fun resumePersistedDownloads() {
        if (!canSync) return
        val items = SyncClient.loadQueue(dataDir)
        if (items.isEmpty()) return
        val grouped = items.groupBy({ it.first }, { it.second })
        for ((id, names) in grouped) {
            val r = rolls.firstOrNull { it.id == id && !it.gone && !it.paused } ?: continue
            names.forEach { r.cloud[it] = true }
            fetchSelected(r, names)
        }
    }

    // ---- Android Exclusive: Direct USB-C / SD Card / SAF Folder & Share/View RAW Import ----
    fun importUris(uris: List<Uri>, targetRoll: RollModel? = null, rollNameHint: String? = null) {
        if (uris.isEmpty()) return
        val r = targetRoll ?: newRoll(rollNameHint)
        activeRoll = r
        r.coming += uris.size
        scope.launch {
            var imported = 0
            var failed = 0
            val dir = File("$dataDir/d/raw/${r.id}").apply { mkdirs() }
            withContext(Dispatchers.IO) {
                for (uri in uris) {
                    runCatching {
                        val origName = queryDisplayName(uri) ?: "IMG_${System.currentTimeMillis()}.raf"
                        var clean = origName.replace(':', '-').trimStart('.')
                        if (clean.isEmpty()) clean = "photo.raf"
                        val stem = clean.substringBeforeLast('.')
                        val ext = clean.substringAfterLast('.', "raf")
                        var candidate = clean; var k = 2
                        while (File(dir, candidate).exists()) { candidate = "$stem-$k.$ext"; k++ }
                        val tmp = File(dir, ".${UUID.randomUUID()}")
                        context.contentResolver.openInputStream(uri)?.use { inp ->
                            tmp.outputStream().use { out -> inp.copyTo(out, 128 * 1024) }
                        } ?: error("Cannot read file")
                        if (!tmp.renameTo(File(dir, candidate))) { tmp.delete(); error("Rename failed") }
                        imported++
                    }.onFailure { failed++ }
                    withContext(Dispatchers.Main) {
                        r.coming = (r.coming - 1).coerceAtLeast(0)
                        scanRoll(r)
                    }
                }
            }
            if (r.photos.isEmpty() && r.saved.isEmpty()) deleteRollLocal(r)
            else {
                writeLocalMetadata(r)
                openRoll(r)
                pushRollToServer(r)
                say(if (failed == 0) "Imported $imported photo${if (imported == 1) "" else "s"}" else "Imported $imported, $failed skipped")
            }
        }
    }

    /** Android Exclusive: Import an entire folder straight from USB-C SD Card, Camera, or Syncthing folder via SAF! */
    fun importSafFolder(treeUri: Uri, saveAsWatchFolder: Boolean = false) {
        runCatching {
            context.contentResolver.takePersistableUriPermission(
                treeUri, Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        }
        if (saveAsWatchFolder) {
            watchFolderUri = treeUri.toString()
            prefs.edit().putString("android.watchFolder", watchFolderUri).apply()
        }
        scope.launch {
            val (folderName, rawUris) = withContext(Dispatchers.IO) {
                val doc = DocumentFile.fromTreeUri(context, treeUri)
                val exts = setOf("raf", "dng", "cr2", "cr3", "nef", "arw", "orf", "rw2", "pef", "tif", "tiff")
                val found = doc?.listFiles()?.filter { f ->
                    f.isFile && (f.name?.substringAfterLast('.', "")?.lowercase() in exts)
                }?.sortedBy { it.name?.lowercase() }?.map { it.uri } ?: emptyList()
                Pair(doc?.name ?: "USB Import", found)
            }
            if (rawUris.isEmpty()) say("No RAW film scans found in $folderName")
            else importUris(rawUris, null, folderName)
        }
    }

    private fun queryDisplayName(uri: Uri): String? = runCatching {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }
    }.getOrNull() ?: uri.lastPathSegment?.substringAfterLast('/')

    // ---- Multi-Lane Thermal-Aware Batch Export (Android 17 dataSync Foreground Service!) ----
    fun startExport(photos: List<PhotoModel>, options: ExportOptions, dest: ExportDestination, safTreeUri: Uri? = null, onShareReady: ((List<Uri>) -> Unit)? = null) {
        if (photos.isEmpty() || (exportJob != null && !exportJob!!.finished)) return
        val eng = engine ?: return
        updateExportOptions(options)
        val job = ExportProgressState(photos, options, dest, safTreeUri)
        exportJob = job
        refreshForegroundNotification()

        scope.launch {
            val bigPixels = photos.maxOfOrNull { (it.shot?.w ?: 0) * (it.shot?.h ?: 0) } ?: 0
            val large = options.longEdge == 0 || options.longEdge > 2048 || options.format == ExportFormat.DNG
            val lanes = hw.exportLanes(bigPixels, large)
            job.activeLanes = lanes
            val sem = Semaphore(lanes)
            val usedNames = HashSet<String>()
            val targets = photos.mapIndexed { idx, p ->
                val base = if (options.naming == 1) {
                    "${p.roll.name.replace(Regex("[/:\\\\]"), "-")} %02d".format(idx + 1)
                } else p.title
                val stem = base + if (options.format == ExportFormat.DNG && options.mask) "-mask" else ""
                var name = "$stem.${options.format.ext}"
                var k = 2
                while (!usedNames.add(name.lowercase())) { name = "$stem ($k).${options.format.ext}"; k++ }
                File("$dataDir/d/out/${p.roll.id}/$name")
            }

            photos.mapIndexed { idx, p ->
                async(Dispatchers.IO) {
                    sem.withPermit {
                        if (job.stopRequested) return@withPermit
                        val eid = p.eid
                        if (eid == null) {
                            withContext(Dispatchers.Main) { job.failed.add("${p.name}: not loaded"); job.done++ }
                            return@withPermit
                        }
                        runCatching {
                            val bytes = Exporter.exportToFile(eng, eid, p.framing, options, targets[idx])
                            when (dest) {
                                ExportDestination.GALLERY -> {
                                    Exporter.saveToGallery(context, targets[idx], options.format)
                                    targets[idx].delete()
                                }
                                ExportDestination.FOLDER -> {
                                    Exporter.saveToSafFolder(context, safTreeUri ?: error("Folder unavailable"), targets[idx], options.format)
                                    targets[idx].delete()
                                }
                                ExportDestination.SHARE -> {}
                            }
                            bytes
                        }.onSuccess { bytes ->
                            withContext(Dispatchers.Main) {
                                job.totalBytes += bytes
                                if (dest == ExportDestination.SHARE) job.files.add(targets[idx])
                                job.done++
                                refreshForegroundNotification()
                            }
                        }.onFailure { err ->
                            withContext(Dispatchers.Main) {
                                job.failed.add("${p.name}: ${err.message}")
                                job.done++
                                refreshForegroundNotification()
                            }
                        }
                    }
                }
            }.awaitAll()

            job.finished = true
            refreshForegroundNotification()
            if (dest == ExportDestination.SHARE && job.files.isNotEmpty() && !job.stopRequested) {
                val uris = job.files.map { f ->
                    FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f)
                }
                onShareReady?.invoke(uris)
            }
        }
    }

    // ---- Offline Pack & On-Device Hardware Benchmark ----
    fun stockOfflinePack() {
        if (syncingOffline || offlineMode) return
        val eng = engine ?: return
        syncingOffline = true
        scope.launch(Dispatchers.IO) {
            val dc = eng.loadDcpPack(cachedOnly = false)
            val looksReply = NativeBridge.toReply(NativeBridge.nativeNetGet("/looks"))
            val arr = if (looksReply.code == 200) runCatching { JSONArray(String(looksReply.data, Charsets.UTF_8)) }.getOrNull() else null
            val total = arr?.length() ?: 0
            var cached = 0
            if (arr != null) {
                for (i in 0 until total) {
                    val s = arr.optString(i, "")
                    if (s.isNotEmpty() && NativeBridge.toReply(NativeBridge.nativeNetGet("/look?id=${urlEnc(s)}")).code == 200) cached++
                }
            }
            withContext(Dispatchers.Main) {
                dcpCount = dc
                looksTotal = total
                looksCached = cached
                syncingOffline = false
            }
        }
    }

    fun runHardwareBenchmark() {
        if (benchRunning) return
        benchRunning = true
        scope.launch(Dispatchers.Default) {
            val bw = if (NativeBridge.loaded) NativeBridge.nativeBenchMemcpy(32L shl 20, 8) else 0.0
            val samplePhoto = rolls.flatMap { it.photos }.firstOrNull { File(it.src.file).exists() }
            val rawMs = if (samplePhoto != null && engine != null) {
                val t0 = System.nanoTime()
                runCatching { engine!!.pixelsBig(samplePhoto.src).close() }
                (System.nanoTime() - t0) / 1_000_000L
            } else null
            withContext(Dispatchers.Main) {
                benchResult = HardwareBenchResult(
                    memcpyGBps = bw,
                    rawDecodeMs = rawMs,
                    gpuFps = hw.liveFps,
                    pageSizeKB = hw.pageSizeBytes / 1024,
                    totalRamGB = hw.totalRamGB,
                    availRamGB = hw.availableRamBytes() / 1_073_741_824.0,
                    thermal = hw.thermalLabel()
                )
                benchRunning = false
            }
        }
    }

    private fun refreshForegroundNotification() {
        val activeExp = exportJob?.takeIf { !it.finished }
        val activeDlRoll = rolls.firstOrNull { downloadingRolls[it.id] == true }
        when {
            activeExp != null -> TransferService.update(
                context,
                "Exporting ${activeExp.options.format.id} (${activeExp.activeLanes} lanes)",
                "Photo ${activeExp.done} of ${activeExp.photos.size} · continues in background",
                activeExp.done,
                activeExp.photos.size
            )
            activeDlRoll != null -> {
                val tot = max(1, if (activeDlRoll.downloadBatchTotal > 0) activeDlRoll.downloadBatchTotal else activeDlRoll.totalCount)
                val dn = if (activeDlRoll.downloadBatchTotal > 0) activeDlRoll.downloadBatchDone else activeDlRoll.photos.size
                TransferService.update(
                    context,
                    "Downloading ${activeDlRoll.name}",
                    "$dn of $tot RAW originals · continues in background",
                    dn,
                    tot
                )
            }
            else -> TransferService.stop(context)
        }
    }

    // ---- Negative Lab Pro Lua Engine Events ----
    private fun applySettingsFromPlugin(p: PhotoModel, s: JSONObject) {
        p.settings = s
        p.version++
        p.cachedPlan = null
        p.done = isConvertedCurve(flatCurve(s.optJSONArray("ToneCurvePV2012Red")))
        redrawThumb(p)
    }

    private fun onEngineEvent(e: EngineEvent) {
        when (e) {
            is EngineEvent.Toast -> say(e.text)
            is EngineEvent.Error -> say(e.text)
            is EngineEvent.Progress -> plugProgress = e.text
            is EngineEvent.Busy -> { plugBusy = e.on; if (!e.on) plugProgress = "" }
            is EngineEvent.Select -> byId[e.id]?.let { if (currentPhoto != null && currentPhoto !== it) currentPhoto = it }
            is EngineEvent.OpenUrl -> say("Open link: ${e.url}")
            is EngineEvent.Settings -> {
                val p = byId[e.id]
                // our own unfinished edit coming back; the sliders may have moved on
                if (p != null && filmLabSession?.backups?.containsKey(p.id) == true) return
                if (p != null) {
                    applySettingsFromPlugin(p, e.settings)
                    keepPhoto(p)
                    if (currentPhoto === p) gpuRedrawTick++
                } else earlySettings[e.id] = e.settings
            }
            is EngineEvent.Window -> {
                val w = PlugWindow(e.json, engine!!)
                val last = plugWindows.lastOrNull()
                if (last != null && last.closed) plugWindows[plugWindows.lastIndex] = w else plugWindows.add(w)
                plugProgress = ""
            }
            is EngineEvent.Update -> plugWindows.lastOrNull { !it.closed }?.update(e.list)
            EngineEvent.CloseWindow -> {
                val w = plugWindows.lastOrNull() ?: return
                w.closed = true
                if (plugWindows.size > 1) plugWindows.removeAt(plugWindows.lastIndex)
                else scope.launch {
                    delay(200)
                    while (plugBusy) delay(150)
                    plugWindows.remove(w)
                    if (plugWindows.isEmpty()) convertSet.forEach(::redrawThumb)
                }
            }
            is EngineEvent.Ask -> {
                val id = e.json.optString("id", "")
                val labels = e.json.optJSONArray("labels") ?: JSONArray()
                val buttons = e.json.optJSONArray("buttons") ?: JSONArray()
                val pairs = (0 until labels.length()).map { Pair(labels.optString(it, "OK"), buttons.optString(it, "ok")) }
                askDialog = AskDialog(id, e.json.optString("title", ""), e.json.optString("text", ""), pairs)
            }
            is EngineEvent.Allow -> allowDialog = AllowDialog(e.id, e.host)
        }
    }

    private fun loadDeletedRolls() {
        val raw = prefs.getString("deletedRolls", null) ?: return
        runCatching {
            val j = JSONObject(raw)
            for (k in j.keys()) deletedRolls[k] = j.optLong(k, 0L)
        }
    }

    private fun persistDeletedRolls() {
        val j = JSONObject()
        for ((k, v) in deletedRolls) j.put(k, v)
        prefs.edit().putString("deletedRolls", j.toString()).apply()
    }
}

/** File names in the order they were taken: numbers count as numbers. */
internal fun compareNames(a: String, b: String): Int {
    var i = 0; var j = 0
    while (i < a.length && j < b.length) {
        if (a[i].isDigit() && b[j].isDigit()) {
            val x = a.substring(i).takeWhile { it.isDigit() }; val y = b.substring(j).takeWhile { it.isDigit() }
            i += x.length; j += y.length
            val p = x.trimStart('0'); val q = y.trimStart('0')
            val c = if (p.length != q.length) p.length - q.length else p.compareTo(q)
            if (c != 0) return c
        } else {
            val c = a[i].lowercaseChar().compareTo(b[j].lowercaseChar())
            if (c != 0) return c
            i++; j++
        }
    }
    return (a.length - i) - (b.length - j)
}
