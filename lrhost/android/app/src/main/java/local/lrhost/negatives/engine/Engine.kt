package local.lrhost.negatives.engine

import android.graphics.Bitmap
import android.os.Handler
import android.os.Looper
import java.util.Base64
import kotlinx.coroutines.CompletableDeferred
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.RandomAccessFile
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

sealed class EngineEvent {
    data class Error(val text: String) : EngineEvent()
    data class Toast(val text: String) : EngineEvent()
    data class Progress(val text: String) : EngineEvent()
    data class Busy(val on: Boolean) : EngineEvent()
    data class Select(val id: Int) : EngineEvent()
    data class OpenUrl(val url: String) : EngineEvent()
    data class Ask(val json: JSONObject) : EngineEvent()
    data class Window(val json: JSONObject) : EngineEvent()
    data class Update(val list: JSONArray) : EngineEvent()
    data object CloseWindow : EngineEvent()
    data class Settings(val id: Int, val settings: JSONObject) : EngineEvent()
    data class Allow(val id: Int, val host: String) : EngineEvent()
}

data class PhotoSource(val file: String, val cache: String) {
    val name: String get() = File(file).name
}

data class LoadedShot(
    val id: Int,
    val info: RawInfo,
    val profile: CameraProfile,
    val neutral: DoubleArray,
    val rot: Int,
    val w: Int,
    val h: Int,
    val thumb: Pic?,
    /** white balance as shot: temperature, tint */
    val wb: DoubleArray = doubleArrayOf(0.0, 0.0)
)

data class PhotoSnapshot(
    val src: PhotoSource,
    val info: RawInfo,
    val prof: CameraProfile,
    val neutral: DoubleArray,
    val settings: JSONObject,
    val look: FilmLook?,
    val rot: Int
)

data class RawBitmap(val w: Int, val h: Int, val bits: Int, val channels: Int, val data: ByteArray)

fun urlEnc(s: String): String = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

fun luaString(s: String): String {
    val sb = StringBuilder("\"")
    for (ch in s) {
        when (ch) {
            '\\' -> sb.append("\\\\")
            '"' -> sb.append("\\\"")
            '\n' -> sb.append("\\n")
            '\r' -> sb.append("\\r")
            '\t' -> sb.append("\\t")
            else -> sb.append(ch)
        }
    }
    sb.append('"')
    return sb.toString()
}

fun jsonToLua(v: Any?): String = when (v) {
    null, JSONObject.NULL -> "nil"
    is Boolean -> if (v) "true" else "false"
    is Number -> {
        val d = v.toDouble()
        if (!d.isFinite()) "0" else if (d == floor(d) && kotlin.math.abs(d) < 1e15) d.toLong().toString() else d.toString()
    }
    is String -> luaString(v)
    is JSONArray -> "{" + (0 until v.length()).joinToString(",") { jsonToLua(v.opt(it)) } + "}"
    is JSONObject -> "{" + v.keys().asSequence().map { k -> "[${luaString(k)}]=${jsonToLua(v.opt(k))}" }.joinToString(",") + "}"
    else -> luaString(v.toString())
}

private fun normCam(s: String): String = s.lowercase().filter { it in 'a'..'z' || it in '0'..'9' || it == '+' }

private fun fnv64(d: ByteArray): String {
    var h = 1469598103934665603L
    for (b in d) { h = (h xor (b.toLong() and 0xFF)) * 1099511628211L }
    return java.lang.Long.toUnsignedString(h, 16).padStart(16, '0')
}

class NativeEngine(
    val dataDir: String,
    val hw: HardwareProfile,
    private val onEvent: (EngineEvent) -> Unit
) {
    companion object {
        const val BIG = 2200
        const val SMALL = 1100
        const val THUMB = 480
        const val CV = 3
        const val PACK_PATH = "/dcp-pack?v=2"
        fun hasPack(): Boolean = NativeBridge.loaded &&
            (NativeBridge.nativeNetCached(PACK_PATH) != 0 || NativeBridge.nativeNetCached("/dcp-pack") != 0)
    }

    private class EnginePhoto(
        val name: String,
        val src: PhotoSource,
        val info: RawInfo,
        val prof: CameraProfile,
        val neutral: DoubleArray,
        var rot: Int
    ) {
        var small: Pic? = null
        var settings: JSONObject = JSONObject()
        var gone: Boolean = false
    }

    private class CachedRaw(val path: String, val handle: Long, val info: RawInfo, val j: JSONObject) {
        val lock = Any()
        // rawLock protects both the cache and the lease count. A handle may
        // be evicted while a decoder is queued on its per-file lock.
        var leases = 0
        var retired = false
        fun close() { retired = true; if (leases == 0) NativeBridge.nativeRawClose(handle) }
    }

    private enum class LookStatus { LOADING, NONE, READY }

    val rootDir = "$dataDir/root"
    private val mainHandler = Handler(Looper.getMainLooper())
    private val luaExec: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "neg-lua") }
    private val rawExec = Executors.newFixedThreadPool(hw.rawWorkers) { r -> Thread(r, "neg-raw") }
    private val netExec = Executors.newFixedThreadPool(2) { r -> Thread(r, "neg-net") }
    private val ioExec = Executors.newSingleThreadExecutor { r -> Thread(r, "neg-io") }
    private val magick = MagickRunner(hw.magickLanes, "$dataDir/tmp")

    private val photos = ArrayList<EnginePhoto>()
    private val looks = HashMap<String, Pair<LookStatus, FilmLook?>>()
    private val lookWaiters = HashMap<String, MutableList<() -> Unit>>()
    private val runs = HashMap<String, String?>()
    private val httpMap = HashMap<String, String>()
    private var hid = 0
    private val fails = HashMap<Int, String>()
    private val used = ArrayList<Int>()
    private val loading = HashSet<Int>()
    private val waiters = HashMap<Int, MutableList<() -> Unit>>()
    private var seenFiles: Map<String, String>? = null
    private var presetsLua = "{}"
    private var machine = ""
    private var prefs = "{}"
    private var iccBytes = ByteArray(0)
    private var luaOpen = false
    private var stepFuture: ScheduledFuture<*>? = null
    private var keepFuture: ScheduledFuture<*>? = null
    private var stepsCount = 0
    private var busyMs = 0.0

    @Volatile var pluginReady = false
        private set

    private val rawLock = Any()
    private val rawLru = ArrayList<CachedRaw>()
    private val dcpsLock = Any()
    private val dcps = HashMap<String, CameraProfile>()
    private val packLock = Any()
    private var packCurrent = false
    private var packBlobs: SharedDcpBlobs? = null
    private var packCams: Map<String, JSONArray> = emptyMap()
    private val asks = HashMap<Int, (Boolean) -> Unit>()
    private val logs = ArrayList<String>()

    init {
        if (NativeBridge.loaded) NativeBridge.nativeSetCores(hw.nativeThreads)
    }

    fun note(s: String) = synchronized(logs) {
        logs.add(s)
        if (logs.size > 400) repeat(100) { logs.removeAt(0) }
    }

    private fun emit(e: EngineEvent) = mainHandler.post { onEvent(e) }

    private fun scheduleStep(delayMs: Long = 0) {
        stepFuture?.cancel(false)
        stepFuture = luaExec.schedule({ step() }, delayMs.coerceAtLeast(0L), TimeUnit.MILLISECONDS)
    }

    private fun eval(src: String): String {
        val r = NativeBridge.nativeLuaEval(src)
        if (r.startsWith("-")) error(r.drop(1))
        return r.drop(1)
    }

    private fun step() {
        val t0 = System.nanoTime()
        val w = runCatching { eval("return tostring(LR.step())").toDoubleOrNull() }.getOrNull() ?: -1.0
        stepsCount++
        busyMs += (System.nanoTime() - t0) / 1e6
        if (w >= 0) scheduleStep(w.toLong())
    }

    private fun <T> onLua(block: () -> T): CompletableDeferred<T> {
        val d = CompletableDeferred<T>()
        luaExec.execute {
            try {
                val res = block()
                if (luaOpen) scheduleStep(0)
                d.complete(res)
            } catch (e: Throwable) {
                d.completeExceptionally(e)
            }
        }
        return d
    }

    private fun realPath(p: String): String? = NativeBridge.nativeReal(p)

    private fun putVirtual(p: String, data: ByteArray) {
        val r = realPath(p) ?: error("bad path $p")
        val f = File(r)
        f.parentFile?.mkdirs()
        f.writeBytes(data)
    }

    private fun treeFiles(dir: File): List<String> {
        if (!dir.exists()) return emptyList()
        val base = dir.absolutePath
        return dir.walkTopDown().filter { it.isFile }
            .map { it.absolutePath.removePrefix(base).trimStart('/') }
            .sorted().toList()
    }

    /** Boot with Negative Lab Pro plug-in fetched/cached from the Mini PC. */
    suspend fun start(hostLua: ByteArray, sdkLua: ByteArray) = onLua {
        File(rootDir).mkdirs()
        NativeBridge.nativeSetRoot(rootDir)
        val st = NativeBridge.toReply(NativeBridge.nativeNetState())
        val sJson = if (st.code == 200) runCatching { JSONObject(String(st.data, Charsets.UTF_8)) }.getOrNull() else null
        if (st.code != 200 || sJson == null) {
            error(if (NativeBridge.nativeNetServer().isEmpty()) "address" else "The mini PC could not be reached.")
        }
        machine = sJson.optString("machine", "")
        prefs = sJson.optString("prefs", "{}")

        val b = NativeBridge.toReply(NativeBridge.nativeNetGet("/bundle"))
        if (b.code != 200 || b.data.size <= 4) error("The plug-in could not be fetched from the mini PC.")
        val bHash = fnv64(b.data)
        val stamp = File("$rootDir/.bundle.hash")
        val oldHash = if (stamp.exists()) runCatching { stamp.readText() }.getOrNull() else null
        if (oldHash != bHash) {
            File("$rootDir/plugin").deleteRecursively()
            File("$rootDir/state").deleteRecursively()
            val n = b.data.u32LE(0)
            var o = 4 + n
            val list = JSONArray(String(b.data, 4, n, Charsets.UTF_8))
            for (i in 0 until list.length()) {
                val x = list.getJSONArray(i)
                val z = x.getInt(1)
                putVirtual(x.getString(0), b.data.copyOfRange(o, o + z))
                o += z
            }
            stamp.writeText(bHash)
        }
        val ownDir = File("$dataDir/own")
        for (f in treeFiles(ownDir)) {
            val d = File(ownDir, f).readBytes()
            if (f.endsWith("#gone")) {
                realPath("/state/" + f.dropLast(5))?.let { File(it).delete() }
            } else {
                putVirtual("/state/$f", d)
            }
        }
        putVirtual("/host/host.lua", hostLua)
        putVirtual("/host/lrsdk.lua", sdkLua)
        for (d in listOf("/state/user/files/temp", "/state/home")) File(realPath(d)!!).mkdirs()
        presetsLua = runCatching {
            val pr = NativeBridge.toReply(NativeBridge.nativeNetGet("/presets"))
            if (pr.code == 200) jsonToLua(JSONObject(String(pr.data, Charsets.UTF_8))) else "{}"
        }.getOrDefault("{}")
        iccBytes = realPath("/plugin/profiles/ProPhoto.icc")?.let { f ->
            if (File(f).exists()) File(f).readBytes() else ByteArray(0)
        } ?: ByteArray(0)

        if (!luaOpen) {
            NativeBridge.nativeLuaOpen(this)
            luaOpen = true
            eval("return assert(loadfile('/host/host.lua'))()")
        } else {
            val escPrefs = prefs.replace("\\", "\\\\").replace("'", "\\'").replace("\n", "\\n")
            eval("LR.cfg.machine=${luaString(machine)}; local r=getmetatable(LR.prefs).__raw; for k,v in pairs(assert(loadstring('return '..'$escPrefs'))()) do r[k]=v end; LR.prefsdirty=false")
        }
        seenFiles = scanStateFiles()
        eval("LR.init()")
        pluginReady = true
        if (hasPack()) netExec.execute { loadDcpPack(cachedOnly = true) }
    }.await()

    /** Standalone boot for Built-in Film Lab (zero Mini PC, network, or plug-in required). */
    suspend fun startStandalone(hostLua: ByteArray, sdkLua: ByteArray) = onLua {
        File(rootDir).mkdirs()
        NativeBridge.nativeSetRoot(rootDir)
        putVirtual("/host/host.lua", hostLua)
        putVirtual("/host/lrsdk.lua", sdkLua)
        for (d in listOf("/state/user/files/temp", "/state/home")) File(realPath(d)!!).mkdirs()
        if (!luaOpen) {
            NativeBridge.nativeLuaOpen(this)
            luaOpen = true
            eval("return assert(loadfile('/host/host.lua'))()")
        }
        if (hasPack()) netExec.execute { loadDcpPack(cachedOnly = true) }
    }.await()

    fun loadDcpPack(cachedOnly: Boolean = false): Int = synchronized(packLock) {
        if (packCurrent) return packCams.size
        if (!cachedOnly || NativeBridge.nativeNetCached(PACK_PATH) != 0) {
            val n = installPack(NativeBridge.toReply(NativeBridge.nativeNetGet(PACK_PATH)), true)
            if (n > 0) return n
        }
        if (packCams.isNotEmpty() || NativeBridge.nativeNetCached("/dcp-pack") == 0) return packCams.size
        installPack(NativeBridge.toReply(NativeBridge.nativeNetGet("/dcp-pack")), false)
    }

    private fun installPack(r: NetReply, current: Boolean): Int {
        if (r.code != 200 || r.data.isEmpty()) return 0
        val inflated = NativeBridge.nativeInflate(r.data) ?: return 0
        if (inflated.size <= 4) return 0
        val hdrLen = inflated.u32LE(0)
        if (4 + hdrLen > inflated.size) return 0
        val meta = runCatching { JSONObject(String(inflated, 4, hdrLen, Charsets.UTF_8)) }.getOrNull() ?: return 0
        val lengths = meta.optJSONArray("blobs") ?: return 0
        val blobs = ArrayList<ByteArray>(lengths.length())
        var at = 4 + hdrLen
        for (i in 0 until lengths.length()) {
            val blen = lengths.optInt(i, -1)
            if (blen < 0 || blen > inflated.size - at) return 0
            blobs.add(inflated.copyOfRange(at, at + blen))
            at += blen
        }
        val camsObj = meta.optJSONObject("cams") ?: return 0
        val cams = HashMap<String, JSONArray>()
        for (k in camsObj.keys()) camsObj.optJSONArray(k)?.let { cams[k] = it }
        if (at != inflated.size || cams.isEmpty()) return 0
        packCurrent = current
        packBlobs = SharedDcpBlobs(blobs)
        packCams = cams
        synchronized(dcpsLock) { dcps.clear() }
        note("dcp-pack ready: ${cams.size} cameras, ${blobs.size} shared blobs")
        return cams.size
    }

    val dcpPackCount: Int get() = synchronized(packLock) { packCams.size }

    fun evictRawCache() = synchronized(rawLock) {
        rawLru.forEach { it.close() }
        rawLru.clear()
    }

    fun relieveMemoryPressure() {
        evictRawCache()
        luaExec.execute {
            while (used.size > 4) {
                val id = used.removeAt(0)
                photos.getOrNull(id - 1)?.small?.close()
                photos.getOrNull(id - 1)?.small = null
            }
        }
    }

    // ---- Called from C/Lua via JNI ----
    @Suppress("unused")
    fun hostCall(op: String, a: String, b: String): String? = when (op) {
        "presets" -> presetsLua
        "config" -> jsonToLua(JSONObject().apply {
            put("home", "/state"); put("plugin", "/plugin"); put("win", false)
            put("machine", machine); put("prefs", prefs)
        })
        "mkdir" -> { realPath(a)?.let { File(it).mkdirs() }; "1" }
        "exists" -> realPath(a)?.let { File(it) }?.takeIf { it.exists() }?.let { if (it.isDirectory) "directory" else "file" }
        "stat" -> realPath(a)?.let { File(it) }?.takeIf { it.exists() }?.let { "${it.length()} ${it.lastModified() / 1000}" }
        "copy" -> {
            val x = realPath(a)?.let(::File); val y = realPath(b)?.let(::File)
            if (x != null && y != null && x.exists()) runCatching { x.copyTo(y, overwrite = true); "1" }.getOrNull() else null
        }
        "list" -> {
            val out = ArrayList<String>()
            fun walk(p: String) {
                val q = p.trimEnd('/')
                val dir = realPath(q)?.let(::File) ?: return
                val kids = dir.list()?.sorted() ?: return
                for (n in kids) {
                    val f = "$q/$n"
                    val isDir = File(dir, n).isDirectory
                    if (b == "tree") { if (isDir) walk(f) else out.add(f) }
                    else if (b == "all" || !isDir) out.add(f)
                }
            }
            walk(a)
            out.joinToString("\n")
        }
        "uuid" -> UUID.randomUUID().toString()
        "time" -> (System.currentTimeMillis() / 1000.0).toString()
        "base64" -> Base64.getEncoder().encodeToString(a.toByteArray(Charsets.UTF_8))
        "prefs" -> {
            if (NativeBridge.nativeNetLater("/state", "/state", a.toByteArray(Charsets.UTF_8)) == 0) {
                emit(EngineEvent.Error("Plug-in settings could not be saved."))
            }
            null
        }
        "progress" -> { emit(EngineEvent.Progress(a)); null }
        "toast" -> { emit(EngineEvent.Toast(a)); null }
        "error" -> { note(a); emit(EngineEvent.Error(a)); null }
        "open" -> { emit(EngineEvent.OpenUrl(a)); null }
        "busy" -> { if (a != "1") scheduleKeep(); emit(EngineEvent.Busy(a == "1")); null }
        "select" -> { emit(EngineEvent.Select(a.toIntOrNull() ?: 0)); null }
        "ask" -> { runCatching { JSONObject(a) }.getOrNull()?.let { emit(EngineEvent.Ask(it)) }; null }
        "window" -> { runCatching { JSONObject(a) }.getOrNull()?.let { emit(EngineEvent.Window(it)) }; null }
        "update" -> { runCatching { JSONArray(a) }.getOrNull()?.let { emit(EngineEvent.Update(it)) }; null }
        "closewindow" -> { scheduleKeep(); emit(EngineEvent.CloseWindow); null }
        "reopen" -> null
        "settings" -> {
            val q = runCatching { JSONObject(a) }.getOrNull()
            val id = q?.optInt("id", 0) ?: 0
            if (id in 1..photos.size) {
                val s = tidySettings(q?.optJSONObject("settings") ?: JSONObject())
                photos[id - 1].settings = s
                emit(EngineEvent.Settings(id, s))
            }
            null
        }
        "http" -> {
            hid++
            val id = hid.toString()
            relayHttp(a) { r -> luaExec.execute { httpMap[id] = jsonToLua(r); step() } }
            id
        }
        "httpResult" -> httpMap.remove(a)
        "render" -> renderOp(a)
        "exec" -> execOp(a)
        else -> { note("unknown op $op"); null }
    }

    private fun tidySettings(s: JSONObject): JSONObject {
        val out = JSONObject()
        for (k in s.keys()) {
            val v = s.opt(k)
            if (v is JSONArray && v.length() == 0) continue
            if (v is JSONObject && v.length() == 0) continue
            out.put(k, v)
        }
        return out
    }

    private fun renderOp(a: String): String? {
        val q = runCatching { JSONObject(a) }.getOrNull() ?: return "bad request"
        val id = q.optInt("id", 0)
        val outPath = q.optString("out", "").takeIf { it.isNotEmpty() }?.let(::realPath) ?: return "bad request"
        if (id !in 1..photos.size) return "bad request"
        val s = tidySettings(q.optJSONObject("settings") ?: JSONObject())
        val (lReady, look) = lookInternal(s)
        if (!lReady) return "wait"
        fails.remove(id)?.let { return it }
        val m = smallInternal(id) ?: return "wait"
        val p = photos[id - 1]
        val sp = ColorSpaceMode.fromId(q.optString("space", "sRGB"))
        val sz = q.optJSONArray("size")?.let { Pair(it.optInt(0, 1024), it.optInt(1, 1024)) }
        val im = renderPic(m, DevelopPlan(p.prof, p.neutral, s, look), cropBox(s), sz, sp, stride = 3)
        return try {
            File(outPath).writeBytes(plainTiff(im, if (sp == ColorSpaceMode.PRO_PHOTO) iccBytes else null))
            null
        } catch (e: Throwable) { e.message ?: "write failed" }
    }

    private fun execOp(c: String): String? {
        if (runs.containsKey(c)) {
            val r = runs[c]
            return if (r != null) { runs.remove(c); r } else "wait"
        }
        val p = parseShellCommand(c)
        val name = p.args.firstOrNull()?.substringAfterLast('/') ?: ""
        if (!name.startsWith("magick") && !name.startsWith("convert")) {
            note("no helper ${c.take(200)}")
            return "127"
        }
        runs[c] = null
        val outFile = p.out?.let(::realPath)
        val errFile = p.err?.let(::realPath)
        magick.run(p.args.drop(1)) { code, o, e ->
            luaExec.execute {
                if (outFile != null) runCatching { File(outFile).writeText(o) }
                if (errFile != null) runCatching { File(errFile).writeText(e) }
                if (code != 0 || e.isNotEmpty()) note("magick $code ${e.take(400)}")
                runs[c] = code.toString()
                step()
            }
        }
        return "wait"
    }

    // ---- Film Looks & Working Pictures ----
    private fun lookInternal(s: JSONObject): Pair<Boolean, FilmLook?> {
        val u = lookId(s)
        if (u.isEmpty()) return Pair(true, null)
        val st = looks[u]
        if (st != null) return when (st.first) {
            LookStatus.LOADING -> Pair(false, null)
            LookStatus.NONE -> Pair(true, null)
            LookStatus.READY -> Pair(true, st.second)
        }
        looks[u] = Pair(LookStatus.LOADING, null)
        netExec.execute {
            val r = NativeBridge.toReply(NativeBridge.nativeNetGet("/look?id=${urlEnc(u)}"))
            val l = if (r.code == 200) runCatching { FilmLook(r.data) }.getOrNull() else null
            luaExec.execute {
                looks[u] = if (l != null) Pair(LookStatus.READY, l) else Pair(LookStatus.NONE, null)
                if (l == null) emit(EngineEvent.Error("Could not load film look ${s.optJSONObject("Look")?.optString("Name", "")}"))
                lookWaiters.remove(u)?.forEach { it() }
                step()
            }
        }
        return Pair(false, null)
    }

    suspend fun lookFor(s: JSONObject): FilmLook? {
        val d = CompletableDeferred<FilmLook?>()
        luaExec.execute {
            val (ready, l) = lookInternal(s)
            if (ready) d.complete(l)
            else lookWaiters.getOrPut(lookId(s)) { mutableListOf() }.add { d.complete(lookInternal(s).second) }
        }
        return d.await()
    }

    private fun smallInternal(id: Int): Pic? {
        used.remove(id); used.add(id)
        while (used.size > hw.workingPhotos) {
            val old = used.removeAt(0)
            photos[old - 1].small?.close()
            photos[old - 1].small = null
        }
        val p = photos[id - 1]
        p.small?.let { return it }
        if (loading.add(id)) {
            rawExec.execute {
                val res = runCatching { smallOf(p.src) }
                luaExec.execute {
                    loading.remove(id)
                    res.onSuccess { p.small = it }.onFailure { fails[id] = it.message ?: "decode error" }
                    waiters.remove(id)?.forEach { it() }
                    step()
                }
            }
        }
        return null
    }

    suspend fun small(id: Int): Pic {
        val d = CompletableDeferred<Pic>()
        luaExec.execute {
            fun give() {
                val m = smallInternal(id)
                if (m != null) d.complete(m)
                else d.completeExceptionally(Exception(fails.remove(id) ?: "The photo could not be read"))
            }
            if (photos[id - 1].small != null) give()
            else { smallInternal(id); waiters.getOrPut(id) { mutableListOf() }.add(::give) }
        }
        return d.await()
    }

    private fun readCachedPic(path: String, arr: JSONArray?): Pic? {
        if (arr == null || arr.length() < 2) return null
        val f = File(path)
        if (!f.exists()) return null
        return runCatching { Pic.fromBytes(f.readBytes(), arr.getInt(0), arr.getInt(1)) }.getOrNull()
    }

    private fun smallOf(src: PhotoSource): Pic {
        val mf = File("${src.cache}.json")
        if (mf.exists()) {
            val m = runCatching { JSONObject(mf.readText()) }.getOrNull()
            readCachedPic("${src.cache}.s", m?.optJSONArray("small"))?.let { return it }
        }
        return withRaw(src.file) { h, info, _ -> shrinkRaw(h, info, SMALL) }
    }

    // ---- RAW LRU Cache (6 decoded handles on Pixel 6 Pro 12 GB RAM!) ----
    private fun cachedRaw(path: String): CachedRaw {
        synchronized(rawLock) {
            val idx = rawLru.indexOfFirst { it.path == path }
            if (idx >= 0) {
                val hit = rawLru.removeAt(idx)
                rawLru.add(hit)
                hit.leases++
                return hit
            }
        }
        val res = NativeBridge.nativeRawOpen(path)
        val handle = (res[0] as? Long) ?: 0L
        val jsonStr = (res[1] as? String) ?: "{}"
        val j = runCatching { JSONObject(jsonStr) }.getOrElse { JSONObject() }
        if (handle == 0L) {
            val e = j.optString("error", "could not open raw")
            error(if (e.contains("nsupported") || e.contains("not RAW")) "not a camera raw file" else e)
        }
        val entry = CachedRaw(path, handle, RawInfo(j), j)
        synchronized(rawLock) {
            val dup = rawLru.indexOfFirst { it.path == path }
            if (dup >= 0) {
                entry.close()
                val hit = rawLru.removeAt(dup)
                rawLru.add(hit)
                hit.leases++
                return hit
            }
            entry.leases++
            rawLru.add(entry)
            while (rawLru.size > hw.decodedRaws) rawLru.removeAt(0).close()
        }
        return entry
    }

    /** marks: the dust and hairs to leave out ([DustMarks.text]). Every caller says it, as the open file is shared. */
    fun <T> withRaw(path: String, marks: String = "", use: (Long, RawInfo, JSONObject) -> T): T {
        val entry = cachedRaw(path)
        try {
            return synchronized(entry.lock) { NativeBridge.nativeRawMarks(entry.handle, marks); use(entry.handle, entry.info, entry.j) }
        } finally {
            synchronized(rawLock) { if (--entry.leases == 0 && entry.retired) entry.close() }
        }
    }

    private fun shrinkRaw(handle: Long, info: RawInfo, maxLong: Int): Pic {
        val arr = NativeBridge.nativeRawShrink(handle, info.crop, maxLong) ?: error("Not enough memory for this photo")
        return Pic.take(arr[0], arr[1].toInt(), arr[2].toInt())
    }

    private fun shrinkPic(pic: Pic, maxLong: Int): Pic {
        val arr = NativeBridge.nativePicShrink(pic.ptr, pic.w, pic.h, maxLong) ?: error("Not enough memory for this photo")
        return Pic.take(arr[0], arr[1].toInt(), arr[2].toInt())
    }

    private fun profileFor(cam: String, camXYZ: DoubleArray): CameraProfile {
        if (dcpPackCount == 0 && hasPack()) loadDcpPack(cachedOnly = true)
        synchronized(dcpsLock) { dcps[cam]?.let { return it } }
        val nk = normCam(cam)
        val packed = synchronized(packLock) { packBlobs?.let { b -> packCams[nk]?.let { Pair(b, it) } } }
        if (packed != null) {
            val p = try { CameraProfile(packed.second, packed.first) }
            catch (e: CameraProfile.FourChannelException) { throw e }
            catch (_: Throwable) { null }
            if (p != null) { synchronized(dcpsLock) { dcps[cam] = p }; return p }
        }
        val r = NativeBridge.toReply(NativeBridge.nativeNetGet("/dcp?name=${urlEnc(cam)}"))
        if (r.code == 200) {
            val p = try { CameraProfile(r.data) }
            catch (e: CameraProfile.FourChannelException) { throw e }
            catch (_: Throwable) { null }
            if (p != null) { synchronized(dcpsLock) { dcps[cam] = p }; return p }
        }
        val tpl = synchronized(dcpsLock) { dcps.values.firstOrNull() }
        val synth = runCatching { CameraProfile(cam, camXYZ, tpl) }.getOrNull()
        if (synth != null) {
            note("offline synthesized profile for $cam")
            synchronized(dcpsLock) { dcps[cam] = synth }
            return synth
        }
        if (r.code == 404) error("No Negative Lab profile for $cam")
        error("Camera profile is on the mini PC, which cannot be reached now")
    }

    private data class ReadResult(val info: RawInfo, val ex: JSONObject?, val prof: CameraProfile, val small: Pic?, val thumb: Pic)

    private fun readPhoto(src: PhotoSource): ReadResult {
        val size = File(src.file).length()
        fun camName(ex: JSONObject?, i: RawInfo) = ex?.optString("unique", "")?.takeIf { it.isNotEmpty() } ?: "${i.make} ${i.model}"
        fun camXYZ(j: JSONObject): DoubleArray {
            val a = j.optJSONArray("cam_xyz") ?: return DoubleArray(0)
            return DoubleArray(a.length()) { a.optDouble(it, 0.0) }
        }
        val mf = File("${src.cache}.json")
        if (mf.exists()) {
            val m = runCatching { JSONObject(mf.readText()) }.getOrNull()
            if (m != null && m.optInt("v") == CV && m.optLong("size") == size) {
                val kept = readCachedPic("${src.cache}.t", m.optJSONArray("thumb"))
                if (kept != null) {
                    var t: Pic = kept
                    // small pictures from before 3.7 were 320 pixels
                    if (kotlin.math.max(t.w, t.h) < THUMB) readCachedPic("${src.cache}.s", m.optJSONArray("small"))?.let { a ->
                        if (kotlin.math.max(a.w, a.h) > THUMB) runCatching {
                            val b = shrinkPic(a, THUMB)
                            b.readBytes()?.let { File("${src.cache}.t").writeBytes(it) }
                            mf.writeText(m.put("thumb", JSONArray().put(b.w).put(b.h)).toString())
                            t = b
                        }
                    }
                    val i = RawInfo(m.getJSONObject("i"))
                    val ex = m.optJSONObject("ex")
                    return ReadResult(i, ex, profileFor(camName(ex, i), camXYZ(m.getJSONObject("i"))), null, t)
                }
            }
        }
        return withRaw(src.file) { h, info, j ->
            val ex = exifCamera(src.file)
            val prof = profileFor(camName(ex, info), camXYZ(j))
            val a = shrinkRaw(h, info, SMALL)
            val t = shrinkPic(a, THUMB)
            File(src.cache).parentFile?.mkdirs()
            val meta = JSONObject().apply {
                put("v", CV); put("size", size); put("ex", ex ?: JSONObject.NULL); put("i", j)
                put("small", JSONArray().put(a.w).put(a.h))
                put("thumb", JSONArray().put(t.w).put(t.h))
            }
            runCatching {
                t.readBytes()?.let { File("${src.cache}.t").writeBytes(it) }
                File("${src.cache}.json").writeText(meta.toString())
            }
            val aBytes = a.readBytes()
            if (aBytes != null) {
                ioExec.execute {
                    if (File(src.file).exists()) runCatching { File("${src.cache}.s").writeBytes(aBytes) }
                }
            }
            ReadResult(info, ex, prof, a, t)
        }
    }

    // ---- Public Async Operations ----
    suspend fun add(src: PhotoSource, rot: Int?, snap: String?): LoadedShot {
        val rd = CompletableDeferred<ReadResult>()
        rawExec.execute { runCatching { readPhoto(src) }.onSuccess(rd::complete).onFailure(rd::completeExceptionally) }
        val r = rd.await()
        return onLua {
            val i = r.info; val n = i.neutral
            val tt = xy2tt(r.prof.neutral2xy(n))
            val defRot = when (i.flip) { 3 -> 2; 5 -> 3; 6 -> 1; else -> 0 }
            val p = EnginePhoto(src.name, src, i, r.prof, n, rot ?: defRot)
            p.small = r.small
            photos.add(p)
            val arg = JSONObject().apply {
                put("name", p.name); put("width", i.crop[2]); put("height", i.crop[3])
                put("make", r.ex?.optString("make", "")?.ifEmpty { i.make } ?: i.make)
                put("model", r.ex?.optString("model", "")?.ifEmpty { i.model } ?: i.model)
                put("iso", i.iso); put("aperture", i.aperture); put("shutter", i.shutter)
                put("focal", i.focal); put("lens", i.lens)
                put("temperature", floor(tt[0] + 0.5)); put("tint", floor(tt[1] + 0.5))
            }
            val id = eval("return tostring(LR.add(${jsonToLua(arg)}))").toIntOrNull() ?: photos.size
            if (r.small != null) smallInternal(id)
            if (!snap.isNullOrEmpty()) eval("LR.unsnap($id,${luaString(snap)})")
            LoadedShot(id, i, r.prof, n, p.rot, i.crop[2], i.crop[3], r.thumb, doubleArrayOf(floor(tt[0] + 0.5), floor(tt[1] + 0.5)))
        }.await()
    }

    suspend fun pixelsBig(src: PhotoSource, marks: String = ""): Pic {
        val d = CompletableDeferred<Pic>()
        rawExec.execute { runCatching { withRaw(src.file, marks) { h, i, _ -> shrinkRaw(h, i, BIG) } }.onSuccess(d::complete).onFailure(d::completeExceptionally) }
        return d.await()
    }

    suspend fun fullHalf(src: PhotoSource, quality: Int = 0, marks: String = ""): Pair<Pic, RawInfo> {
        val d = CompletableDeferred<Pair<Pic, RawInfo>>()
        rawExec.execute {
            runCatching {
                withRaw(src.file, marks) { h, info, _ ->
                    val arr = NativeBridge.nativeRawFullHalf(h, quality, info.crop) ?: error("Not enough memory for full zoom")
                    Pair(Pic.take(arr[0], arr[1].toInt(), arr[2].toInt()), info)
                }
            }.onSuccess(d::complete).onFailure(d::completeExceptionally)
        }
        return d.await()
    }

    suspend fun analyzeNegative(id: Int, borderBuffer: Double): FilmLab.Analysis {
        val m = small(id)
        val snap = photoState(id)
        val d = CompletableDeferred<FilmLab.Analysis>()
        rawExec.execute {
            runCatching { FilmLab.analyze(m, snap.prof, snap.neutral, snap.settings, borderBuffer) }
                .onSuccess(d::complete).onFailure(d::completeExceptionally)
        }
        return d.await()
    }

    private val filmScans = object : LinkedHashMap<String, ByteArray>(64, 0.75f, true) {
        override fun removeEldestEntry(e: MutableMap.MutableEntry<String, ByteArray>?) = size > 600
    }

    /** Where the picture is inside the film's edges, if that was measured: left, top, right, bottom. Reads a small file the first time. */
    fun filmEdge(cache: String): DoubleArray? {
        val b = synchronized(filmScans) { filmScans["$cache.film"] } ?: runCatching { File("$cache.film2").takeIf { it.exists() }?.readBytes() }.getOrNull()
            ?.takeIf { it.size == NativeBridge.nativeFilmScanSize() }?.also { synchronized(filmScans) { filmScans["$cache.film"] = it } } ?: return null
        val f = java.nio.ByteBuffer.wrap(b).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        return DoubleArray(4) { f.getFloat(4 * (3 + it)).toDouble() } // NFEdge.rect in film.h
    }

    /** Film Lab 2: measure one scan (film edge and densities). Kept in memory and next to the photo's other small files. */
    suspend fun scanFilm(id: Int): Pair<ByteArray, Int> {
        val st = photoState(id)
        val b = cropBox(st.settings)
        val cropped = !b.contentEquals(doubleArrayOf(0.0, 0.0, 1.0, 1.0))
        val key = st.src.cache + ".film" + if (cropped) b.joinToString("") { "-%.3f".format(java.util.Locale.ROOT, it) } else ""
        synchronized(filmScans) { filmScans[key] }?.let { return Pair(it, st.info.filmCamera) }
        val file = File("${st.src.cache}.film2")
        if (!cropped && file.exists()) {
            val kept = runCatching { file.readBytes() }.getOrNull()
            if (kept != null && kept.size == NativeBridge.nativeFilmScanSize()) {
                synchronized(filmScans) { filmScans[key] = kept }
                return Pair(kept, st.info.filmCamera)
            }
        }
        val m = small(id)
        val d = CompletableDeferred<ByteArray>()
        rawExec.execute {
            runCatching {
                NativeBridge.nativeFilmScan(m.ptr, m.w, m.h, if (cropped) FloatArray(4) { b[it].toFloat() } else null)
                    ?: error("The film could not be measured")
            }.onSuccess(d::complete).onFailure(d::completeExceptionally)
        }
        val s = d.await()
        synchronized(filmScans) { filmScans[key] = s }
        // .film1: measured by the first version, which took dark sides of a picture for film edge
        if (!cropped) runCatching { file.writeBytes(s); File("${st.src.cache}.film1").delete() }
        return Pair(s, st.info.filmCamera)
    }

    /** When the photo was scanned, in seconds by the camera's clock; 0 when the file does not say. */
    suspend fun scanTime(id: Int): Double = photoState(id).info.time.toDouble().coerceAtLeast(0.0)

    /** The average camera colour at a tapped spot (0..1 of the uncropped picture). */
    suspend fun filmColour(id: Int, x: Double, y: Double): DoubleArray {
        val m = small(id)
        val a = NativeBridge.nativeHalfPixelAvg(m.ptr, m.w, m.h, x, y)
        if (a == null || a[3] <= 0f) error("Tap inside the photo")
        return DoubleArray(3) { (a[it] / a[3]).toDouble() }
    }

    suspend fun pickWhite(id: Int, x: Double, y: Double): JSONObject {
        val m = small(id)
        val snap = photoState(id)
        val avg = NativeBridge.nativeHalfPixelAvg(m.ptr, m.w, m.h, x, y) ?: error("Could not sample border")
        val n = avg[3].toDouble()
        val c = doubleArrayOf(avg[0].toDouble(), avg[1].toDouble(), avg[2].toDouble())
        val mx = c.max()
        if (n <= 0 || mx / n > 0.995) error("That spot is overexposed. Tap the film border, not bare light.")
        val t = xy2tt(snap.prof.neutral2xy(DoubleArray(3) { max(c[it] / mx, 1e-4) }))
        return JSONObject().apply {
            put("WhiteBalance", "Custom")
            put("Temperature", t[0].coerceIn(2000.0, 50000.0).toInt().toDouble())
            put("Tint", t[1].coerceIn(-150.0, 150.0).toInt().toDouble())
        }
    }

    suspend fun photoState(id: Int): PhotoSnapshot {
        val (p, s, rot) = onLua {
            if (id !in 1..photos.size || photos[id - 1].gone) error("Photo was removed")
            val ph = photos[id - 1]
            Triple(ph, JSONObject(ph.settings.toString()), ph.rot)
        }.await()
        return PhotoSnapshot(p.src, p.info, p.prof, p.neutral, s, lookFor(s), rot)
    }

    suspend fun select(ids: List<Int>, active: Int) {
        runCatching { onLua { eval("LR.select{${ids.joinToString(",")}} LR.catalog.active=LR.catalog.photos[$active]") }.await() }
    }

    suspend fun snap(ids: List<Int>): Map<Int, String> = runCatching {
        onLua { ids.associateWith { eval("return LR.snap($it)") } }.await()
    }.getOrDefault(emptyMap())

    suspend fun restoreEdit(id: Int, snap: String, rotation: Int) = onLua {
        if (id !in 1..photos.size || photos[id - 1].gone) error("Photo was removed")
        eval("LR.unsnap($id,${luaString(snap)})")
        photos[id - 1].rot = rotation and 3
    }.await()

    fun remove(id: Int) = luaExec.execute {
        if (id !in 1..photos.size) return@execute
        runCatching { eval("LR.remove($id)") }
        val p = photos[id - 1]
        p.small?.close(); p.small = null; p.gone = true
        synchronized(rawLock) {
            val it = rawLru.iterator()
            while (it.hasNext()) { val e = it.next(); if (e.path == p.src.file) { e.close(); it.remove() } }
        }
    }

    fun rotate(id: Int, rot: Int) = luaExec.execute { if (id in 1..photos.size) photos[id - 1].rot = rot and 3 }

    fun prepare(ids: List<Int>, s: JSONObject) = luaExec.execute {
        val payload = jsonToLua(s)
        for (i in ids) runCatching { eval("LR.prepare($i,$payload)") }
        step()
    }

    fun callLua(src: String) = luaExec.execute {
        runCatching { eval(src); step() }.onFailure { emit(EngineEvent.Error(it.message ?: "Lua error")) }
    }

    fun menu(file: String) = callLua("LR.menu(${luaString(file)})")
    fun tap(id: Int) = callLua("LR.event($id,'tap')")
    fun setControl(id: Int, value: Any?) = callLua("LR.event($id,'value',${jsonToLua(value)})")
    suspend fun setControlNow(id: Int, value: Any?) { runCatching { onLua { eval("LR.event($id,'value',${jsonToLua(value)})"); step() }.await() } }
    fun closeWindow(reason: String) = callLua("LR.close(${luaString(reason)})")
    fun answerAsk(id: String, value: Any?) = callLua("LR.answer(${luaString(id)},${jsonToLua(value)})")
    fun allowed(id: Int, ok: Boolean) { synchronized(asks) { asks.remove(id) }?.invoke(ok) }

    fun pluginImage(vPath: String): ByteArray? = realPath(vPath)?.let(::File)?.takeIf { it.exists() }?.readBytes()

    suspend fun dng(id: Int, merged: Boolean): ByteArray {
        val st = photoState(id)
        val s = if (merged) mergeCurves(st.settings) else st.settings
        val l = lookFor(s)
        val m = small(id)
        val d = CompletableDeferred<ByteArray>()
        rawExec.execute {
            runCatching {
                val preview = renderPic(m, DevelopPlan(st.prof, st.neutral, s, l), doubleArrayOf(0.0, 0.0, 1.0, 1.0), Pair(1100, 1100), ColorSpaceMode.SRGB, 4)
                val jpeg = rgbaToJpeg(preview)
                withRaw(st.src.file) { h, _, _ ->
                    val packed = NativeBridge.nativeRawPack(h, 512, 512) ?: error("Not enough memory for DNG")
                    val rawBytes = packed[0] as ByteArray
                    val tileSizes = packed[1] as IntArray
                    makeDng(st.info, st.rot, st.prof, st.neutral, s, preview, jpeg, l, tileSizes, 512, rawBytes)
                }
            }.onSuccess(d::complete).onFailure(d::completeExceptionally)
        }
        return d.await()
    }

    private fun rgbaToJpeg(p: Pixels): ByteArray? = runCatching {
        val bmp = Bitmap.createBitmap(p.w, p.h, Bitmap.Config.ARGB_8888)
        bmp.copyPixelsFromBuffer(ByteBuffer.wrap(p.data))
        val out = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.JPEG, 88, out)
        bmp.recycle()
        out.toByteArray()
    }.getOrNull()

    suspend fun develop(id: Int, longEdge: Int?, space: ColorSpaceMode, bits: Int, channels: Int, sharpen: Double, best: Boolean = true, clean: Boolean = false): Pair<RawBitmap, RawInfo> {
        val st = photoState(id)
        val d = CompletableDeferred<Pair<RawBitmap, RawInfo>>()
        rawExec.execute {
            runCatching {
                val b = cropBox(st.settings); val c = st.info.crop
                val x0 = (c[0] + b[0] * c[2]).toInt()
                val y0 = (c[1] + b[1] * c[3]).toInt()
                val cw = max(1, min(st.info.w - x0, ((b[2] - b[0]) * c[2]).toInt()))
                val ch = max(1, min(st.info.h - y0, ((b[3] - b[1]) * c[3]).toInt()))
                val f = if (longEdge != null && longEdge > 0) min(1.0, longEdge.toDouble() / max(cw, ch)) else 1.0
                var outW = max(1, Math.round(cw * f).toInt())
                var outH = max(1, Math.round(ch * f).toInt())
                if ((st.rot and 1) == 1) { val tmp = outW; outW = outH; outH = tmp }
                val plan = DevelopPlan(st.prof, st.neutral, st.settings, st.look, fine = true)
                val bytes = withRaw(st.src.file, DustMarks.text(st.settings)) { h, _, _ ->
                    NativeBridge.nativeDevelop(
                        h, FilmPrint.fileQuality(st.settings, best, clean, st.info.period), intArrayOf(x0, y0, cw, ch), st.rot, outW, outH,
                        sharpen.toFloat(), space.matrixFloat, space.curve, bits, channels,
                        plan.jniScalars, plan.jniInts,
                        plan.curve?.data, plan.main?.data, plan.rgb[0].data, plan.rgb[1].data, plan.rgb[2].data,
                        plan.hsv, plan.look?.lut,
                        plan.film?.values, plan.film?.tools?.text, c, FloatArray(4) { b[it].toFloat() }
                    ) ?: error("Not enough memory to develop photo")
                }
                Pair(RawBitmap(outW, outH, bits, channels, bytes), st.info)
            }.onSuccess(d::complete).onFailure(d::completeExceptionally)
        }
        return d.await()
    }

    data class UltraHdrResult(val sdrRgba: ByteArray, val gainMapAlpha8: ByteArray, val w: Int, val h: Int, val gmW: Int, val gmH: Int, val info: RawInfo)

    suspend fun developUltraHdr(id: Int, longEdge: Int?, space: ColorSpaceMode, sharpen: Double, best: Boolean = true, clean: Boolean = false): UltraHdrResult {
        val st = photoState(id)
        val d = CompletableDeferred<UltraHdrResult>()
        rawExec.execute {
            runCatching {
                val b = cropBox(st.settings); val c = st.info.crop
                val x0 = (c[0] + b[0] * c[2]).toInt()
                val y0 = (c[1] + b[1] * c[3]).toInt()
                val cw = max(1, min(st.info.w - x0, ((b[2] - b[0]) * c[2]).toInt()))
                val ch = max(1, min(st.info.h - y0, ((b[3] - b[1]) * c[3]).toInt()))
                val f = if (longEdge != null && longEdge > 0) min(1.0, longEdge.toDouble() / max(cw, ch)) else 1.0
                var outW = max(1, Math.round(cw * f).toInt())
                var outH = max(1, Math.round(ch * f).toInt())
                if ((st.rot and 1) == 1) { val tmp = outW; outW = outH; outH = tmp }
                val plan = DevelopPlan(st.prof, st.neutral, st.settings, st.look, fine = true)
                val res = withRaw(st.src.file, DustMarks.text(st.settings)) { h, _, _ ->
                    NativeBridge.nativeDevelopUltraHdr(
                        h, FilmPrint.fileQuality(st.settings, best, clean, st.info.period), intArrayOf(x0, y0, cw, ch), st.rot, outW, outH,
                        sharpen.toFloat(), space.matrixFloat, space.curve,
                        plan.jniScalars, plan.jniInts,
                        plan.curve?.data, plan.main?.data, plan.rgb[0].data, plan.rgb[1].data, plan.rgb[2].data,
                        plan.hsv, plan.look?.lut,
                        plan.film?.values, plan.film?.tools?.text, c, FloatArray(4) { b[it].toFloat() }
                    ) ?: error("Ultra HDR develop failed")
                }
                UltraHdrResult(res[0] as ByteArray, res[1] as ByteArray, outW, outH, res[2] as Int, res[3] as Int, st.info)
            }.onSuccess(d::complete).onFailure(d::completeExceptionally)
        }
        return d.await()
    }

    private fun relayHttp(q: String, done: (JSONObject) -> Unit) = netExec.execute {
        fun go(): JSONObject {
            val r = NativeBridge.toReply(NativeBridge.nativeNetPost("/relay", q.toByteArray(Charsets.UTF_8)))
            return runCatching { JSONObject(String(r.data, Charsets.UTF_8)) }.getOrElse { JSONObject().put("error", "Mini PC not reachable") }
        }
        val r = go()
        val h = r.optString("ask", "")
        if (h.isEmpty()) return@execute done(r)
        val id = synchronized(asks) {
            val next = (asks.keys.maxOrNull() ?: 0) + 1
            asks[next] = { ok ->
                netExec.execute {
                    if (!ok) done(JSONObject().put("error", r.optString("error", "blocked")))
                    else { NativeBridge.nativeNetPost("/allow?host=${urlEnc(h)}", ByteArray(0)); done(go()) }
                }
            }
            next
        }
        emit(EngineEvent.Allow(id, h))
    }

    private fun scanStateFiles(): Map<String, String> {
        val out = HashMap<String, String>()
        for (d in listOf("Library", "home")) {
            val base = File("$rootDir/state/$d")
            for (f in treeFiles(base)) {
                val file = File(base, f)
                out["$d/$f"] = "${file.length()} ${file.lastModified()}"
            }
        }
        return out
    }

    private fun scheduleKeep() {
        keepFuture?.cancel(false)
        keepFuture = luaExec.schedule({
            val was = seenFiles ?: return@schedule
            val now = scanStateFiles()
            seenFiles = now
            for (f in (now.keys + was.keys)) {
                if (now[f] == was[f]) continue
                val src = File("$rootDir/state/$f")
                val bytes = if (now[f] != null && src.exists()) src.readBytes() else null
                val path = "/own?path=${urlEnc(f)}"
                val own = File("$dataDir/own/$f")
                own.parentFile?.mkdirs()
                if (bytes == null) { own.delete(); File("${own.path}#gone").writeBytes(ByteArray(0)) }
                else { File("${own.path}#gone").delete(); own.writeBytes(bytes) }
                NativeBridge.nativeNetLater(path + if (bytes == null) "&gone" else "", path, bytes ?: ByteArray(0))
            }
        }, 400, TimeUnit.MILLISECONDS)
    }
}

/** Exact EXIF Make/Model/UniqueCameraModel reader mirroring Engine.swift exifCamera(). */
fun exifCamera(path: String): JSONObject? = runCatching {
    RandomAccessFile(path, "r").use { raf ->
        fun at(o: Long, n: Int): ByteArray {
            if (o < 0 || o >= raf.length()) return ByteArray(0)
            raf.seek(o)
            val b = ByteArray(min(n.toLong(), raf.length() - o).toInt())
            raf.readFully(b)
            return b
        }
        fun find(b: ByteArray, s: String): Int? {
            val k = s.toByteArray(Charsets.ISO_8859_1)
            for (i in 0..(b.size - k.size)) {
                var ok = true
                for (j in k.indices) if (b[i + j] != k[j]) { ok = false; break }
                if (ok) return i
            }
            return null
        }
        val h = at(0, 65536 + 16)
        if (h.size <= 100) return@use null
        var o = 0L
        if (String(h, 0, 8, Charsets.ISO_8859_1) == "FUJIFILM") {
            val j = ((h[84].toInt() and 0xFF) shl 24) or ((h[85].toInt() and 0xFF) shl 16) or
                ((h[86].toInt() and 0xFF) shl 8) or (h[87].toInt() and 0xFF)
            val k = find(at(j.toLong(), 65542), "Exif\u0000\u0000") ?: return@use null
            o = j.toLong() + k + 6
        } else if (String(h, 4, 4, Charsets.ISO_8859_1) == "ftyp") {
            val k = find(h, "CMT1") ?: return@use null
            o = k.toLong() + 4
        }
        val t = at(o, 8)
        if (t.size < 8) return@use null
        val le = (t[0].toInt() and 0xFF) == 73
        fun rd(b: ByteArray, s: Int, len: Int): Int {
            var v = 0
            if (le) for (idx in (s + len - 1) downTo s) v = (v shl 8) or (b[idx].toInt() and 0xFF)
            else for (idx in s until s + len) v = (v shl 8) or (b[idx].toInt() and 0xFF)
            return v
        }
        val d = o + rd(t, 4, 4)
        val c = at(d, 2 + 12 * 200)
        if (c.size <= 14) return@use null
        val r = HashMap<Int, String>()
        val cnt = min(200, rd(c, 0, 2))
        for (i in 0 until cnt) {
            val e = 2 + 12 * i
            if (e + 12 > c.size) break
            val tag = rd(c, e, 2)
            if (tag == 271 || tag == 272 || tag == 50708) {
                val z = rd(c, e + 4, 4)
                if (z >= 4096) continue
                val v = if (z > 4) at(o + rd(c, e + 8, 4), z) else c.copyOfRange(e + 8, e + 8 + z)
                val zero = v.indexOf(0)
                r[tag] = String(if (zero >= 0) v.copyOf(zero) else v, Charsets.UTF_8).trim()
            }
        }
        val a = r[271] ?: return@use null
        val b = r[272] ?: return@use null
        JSONObject().put("make", a).put("model", b).apply { r[50708]?.let { put("unique", it) } }
    }
}.getOrNull()
