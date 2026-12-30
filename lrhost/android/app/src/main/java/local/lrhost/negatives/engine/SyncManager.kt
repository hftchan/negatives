package local.lrhost.negatives.engine

import java.io.File
import java.io.FileOutputStream
import java.util.Base64
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.asRequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject

/**
 * 100% wire-compatible Mini PC sync client matching iOS Sync.swift & serve.mjs:
 * - Works over public Tailscale Funnel HTTPS (no VPN needed!) AND private Tailnet HTTP
 * - Supports rough-positive contact sheet previews (GET /sync/previews?roll=<id>&invert=1)
 * - Uploads user-converted thumbnails (POST /sync/thumb)
 * - Persists pending RAW downloads in d/downloads.json for seamless resume
 */
object SyncClient {
    val clientId: String = UUID.randomUUID().toString()
    private val JSON_MT = "application/json; charset=utf-8".toMediaType()
    private val OCTET_MT = "application/octet-stream".toMediaType()
    private val JPEG_MT = "image/jpeg".toMediaType()

    private fun baseUrl(): String {
        if (NativeBridge.loaded && NativeBridge.nativeNetIsOffline() != 0) error("Turn off Offline Mode first.")
        val base = if (NativeBridge.loaded) NativeBridge.nativeNetServer() else ""
        if (base.isEmpty()) error("Set the mini PC address in Settings first.")
        return base.trimEnd('/')
    }

    suspend fun request(method: String = "GET", path: String, body: ByteArray? = null): Pair<Int, ByteArray> =
        withContext(Dispatchers.IO) {
            val url = baseUrl() + path
            val rb = Request.Builder().url(url).header("Cache-Control", "no-cache").header("X-Client-Id", clientId)
            when (method.uppercase()) {
                "POST" -> rb.post((body ?: ByteArray(0)).toRequestBody(JSON_MT))
                "HEAD" -> rb.head()
                else -> rb.get()
            }
            NativeBridge.httpClient.newCall(rb.build()).execute().use { resp ->
                Pair(resp.code, resp.body?.bytes() ?: ByteArray(0))
            }
        }

    /** Does a mini PC answer at this address? */
    suspend fun answers(address: String): Boolean = withContext(Dispatchers.IO) {
        runCatching {
            NativeBridge.httpClient.newCall(Request.Builder().url("$address/sync/ping").header("Cache-Control", "no-cache").build()).execute().use {
                it.code == 200 && JSONObject(it.body?.string() ?: "").optBoolean("sync")
            }
        }.getOrDefault(false)
    }

    /** The live link to the mini PC. Returns when it closes; false when this mini PC does not have one. */
    suspend fun streamEvents(onConnected: suspend () -> Unit, onEvent: suspend (JSONObject) -> Unit): Boolean =
        withContext(Dispatchers.IO) {
            val req = Request.Builder().url(baseUrl() + "/sync/events").header("Accept", "text/event-stream")
                .header("Cache-Control", "no-cache").header("X-Client-Id", clientId).get().build()
            val call = NativeBridge.sseClient.newCall(req)
            coroutineScope {
                // reading blocks its thread: closing the connection is what ends it when we are told to stop
                val stop = launch { try { awaitCancellation() } finally { call.cancel() } }
                try {
                    call.execute().use { resp ->
                        if (resp.code == 404) return@coroutineScope false
                        if (resp.code != 200) error("HTTP ${resp.code}")
                        val lines = resp.body?.source() ?: error("No live link")
                        onConnected()
                        while (isActive) {
                            val line = lines.readUtf8Line() ?: break
                            if (!line.startsWith("data: ")) continue
                            val e = runCatching { JSONObject(line.substring(6)) }.getOrNull() ?: continue
                            if (e.optString("sender") != clientId) onEvent(e)
                        }
                    }
                    true
                } finally { stop.cancel() }
            }
        }

    class DiskFull : Exception("The mini PC's disk is full, so new photos are not being sent. They are safe here. Free some space on it, then tap Sync.")

    suspend fun uploadRaw(rollId: String, name: String, file: File) = withContext(Dispatchers.IO) {
        val url = baseUrl() + "/sync/raw?roll=${urlEnc(rollId)}&name=${urlEnc(name)}"
        val req = Request.Builder()
            .url(url)
            .header("Cache-Control", "no-cache")
            .post(file.asRequestBody(OCTET_MT))
            .build()
        val code = NativeBridge.transferClient.newCall(req).execute().use { it.code }
        if (code == 507) throw DiskFull()
        if (code != 200 && code != 409) error("$name could not be sent (HTTP $code)")
    }

    suspend fun uploadThumb(rollId: String, name: String, jpeg: ByteArray, rot: Int) = withContext(Dispatchers.IO) {
        runCatching {
            val url = baseUrl() + "/sync/thumb?roll=${urlEnc(rollId)}&name=${urlEnc(name)}&rot=${rot and 3}"
            val req = Request.Builder().url(url).post(jpeg.toRequestBody(JPEG_MT)).build()
            NativeBridge.httpClient.newCall(req).execute().close()
        }
    }

    /** tag: which version of the picture this is; rot: how it was turned when it was drawn (your own edits only) */
    class Preview(val jpg: ByteArray, val tag: String?, val rot: Int)

    /** Small pictures of photos whose original is not here, some at a time. have: the tags of the ones already here. Second: there are more. */
    suspend fun fetchPreviews(rollId: String, have: Map<String, String>): Pair<Map<String, Preview>, Boolean>? = withContext(Dispatchers.IO) {
        val ask = JSONObject().put("have", JSONObject(have)).toString().toByteArray(Charsets.UTF_8)
        val (code, data) = runCatching { request("POST", "/sync/previews?roll=${urlEnc(rollId)}&invert=1", ask) }.getOrNull() ?: return@withContext null
        if (code != 200) return@withContext null
        runCatching { readPreviews(JSONObject(String(data, Charsets.UTF_8))) }.getOrNull()
    }

    /** Also understands a mini PC from before 3.7, which sends all of them at once as plain pictures. */
    internal fun readPreviews(j: JSONObject): Pair<Map<String, Preview>, Boolean> {
        val list = j.optJSONObject("photos") ?: j
        val out = LinkedHashMap<String, Preview>()
        for (k in list.keys()) {
            val o = list.optJSONObject(k)
            val b = runCatching { Base64.getMimeDecoder().decode(o?.optString("jpg") ?: list.optString(k)) }.getOrNull()?.takeIf { it.isNotEmpty() } ?: continue
            out[k] = Preview(b, o?.optString("tag")?.takeIf { it.isNotEmpty() }, o?.optInt("rot", 0) ?: 0)
        }
        return Pair(out, j.optJSONObject("photos") != null && j.optBoolean("more"))
    }

    internal fun writePreviews(all: Map<String, Preview>): String {
        val photos = JSONObject()
        for ((k, p) in all) photos.put(k, JSONObject().put("jpg", Base64.getEncoder().encodeToString(p.jpg)).put("rot", p.rot).apply { if (p.tag != null) put("tag", p.tag) })
        return JSONObject().put("photos", photos).toString()
    }

    class NeedsWifi : java.io.IOException("Waiting for Wi-Fi")

    /** Asking again is no use: the mini PC does not have the photo, or the key in its address is wrong. */
    class Refused(text: String) : Exception(text)

    /** nil: fine. A busy or restarting mini PC, or a fast route that went away, is worth another try. */
    internal fun problem(code: Int, path: String, continued: Boolean): Exception? = when {
        code == 200 || (code == 206 && continued) -> null
        code >= 500 || code == 408 || code == 429 || path.startsWith("/fast/") || continued -> java.io.IOException("The mini PC answered with error $code.")
        code == 404 -> Refused("The mini PC does not have this photo, or its address is not right.")
        else -> Refused("The mini PC answered with error $code.")
    }
    /** "bytes 4-9/10": where the answer starts and how long the whole photo is */
    internal fun span(range: String?): Pair<Long, Long>? =
        Regex("""bytes (\d+)-\d+/(\d+)""").matchEntire(range ?: "")?.destructured?.let { (a, n) -> Pair(a.toLong(), n.toLong()) }

    private val busy = java.util.concurrent.ConcurrentHashMap<String, kotlinx.coroutines.sync.Mutex>()

    /** Fetches one original. What came in before a cut stays in a hidden file, so the next try (also after a restart) goes on from there. */
    suspend fun downloadRaw(rollId: String, name: String, dest: File, allowed: () -> Boolean = { true }, onProgress: ((Long, Long) -> Unit)? = null) =
        withContext(Dispatchers.IO) {
            // a transfer that was just paused may still be closing its file
            busy.getOrPut(dest.path) { kotlinx.coroutines.sync.Mutex() }.withLock {
                val url = baseUrl() + "/sync/raw?roll=${urlEnc(rollId)}&name=${urlEnc(name)}"
                dest.parentFile?.mkdirs()
                val part = File(dest.parentFile, ".${dest.name}.part")
                val mark = File(part.path + ".tag")
                var lastErr: Throwable = Exception("Download failed")
                for (attempt in 0..2) {
                    if (attempt > 0) kotlinx.coroutines.delay(attempt * 1500L)
                    try {
                        fetchOnce(url, part, mark, allowed, onProgress)
                        ensureActive()
                        if (!part.renameTo(dest)) error("Could not finalize ${dest.name}")
                        mark.delete()
                        return@withLock
                    } catch (e: Throwable) {
                        ensureActive()
                        if (e is NeedsWifi || e is Refused) throw e
                        lastErr = e
                    }
                }
                throw lastErr
            }
        }

    internal suspend fun fetchOnce(url: String, part: File, mark: File, allowed: () -> Boolean, onProgress: ((Long, Long) -> Unit)?) = coroutineScope {
        if (!allowed()) throw NeedsWifi()
        val tag = if (mark.exists()) mark.readText() else ""
        val have = if (tag.isNotEmpty()) part.length() else 0L
        val req = Request.Builder().url(url).header("Accept-Encoding", "identity")
        if (have > 0L) req.header("Range", "bytes=$have-").header("If-Range", tag)
        val call = NativeBridge.transferClient.newCall(req.get().build())
        // reading blocks its thread: closing the connection is what makes Pause work at once
        val stop = launch { try { awaitCancellation() } finally { call.cancel() } }
        try {
            call.execute().use { resp ->
                if (resp.code == 416) { part.delete(); mark.delete() }
                problem(resp.code, resp.request.url.encodedPath, have > 0L)?.let { throw it }
                val body = resp.body ?: throw java.io.IOException("Empty response")
                val span = if (resp.code == 206) span(resp.header("Content-Range")) else null
                if (resp.code == 206 && span?.first != have) { part.delete(); mark.delete(); throw java.io.IOException("The download could not go on.") }
                var got = if (span != null) have else 0L
                val total = span?.second ?: body.contentLength()
                if (span == null) { mark.delete(); FileOutputStream(part).close(); resp.header("ETag")?.takeIf { it.startsWith("\"") }?.let { mark.writeText(it) } }
                FileOutputStream(part, true).use { out ->
                    val input = body.byteStream()
                    val buf = ByteArray(128 * 1024)
                    while (true) {
                        ensureActive()
                        if (!allowed()) throw NeedsWifi()
                        val n = input.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        got += n
                        onProgress?.invoke(got, total)
                    }
                }
                if (got <= 0L || (total > 0L && got != total)) { if (got > total) { part.delete(); mark.delete() }; throw java.io.IOException("The download was cut short.") }
            }
        } finally { stop.cancel() }
    }

    /** What is left of downloads in this folder: all of it, or only what app versions before 4.1 could leave behind. */
    fun clearParts(folder: File, all: Boolean) {
        val old = Regex("""\.[0-9a-f-]{36}\.part""")
        folder.listFiles()?.forEach { if (old.matches(it.name) || (all && it.name.startsWith(".") && (it.name.endsWith(".part") || it.name.endsWith(".part.tag")))) it.delete() }
    }

    fun loadQueue(dataDir: String): List<Pair<String, String>> {
        val f = File("$dataDir/d/downloads.json")
        if (!f.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(f.readText())
            (0 until arr.length()).mapNotNull { i ->
                val pair = arr.optJSONArray(i)
                if (pair != null && pair.length() == 2) Pair(pair.getString(0), pair.getString(1)) else null
            }
        }.getOrDefault(emptyList())
    }

    fun saveQueue(dataDir: String, items: List<Pair<String, String>>) {
        val f = File("$dataDir/d/downloads.json")
        if (items.isEmpty()) { f.delete(); return }
        f.parentFile?.mkdirs()
        val arr = JSONArray()
        for ((r, n) in items) arr.put(JSONArray().put(r).put(n))
        val tmp = File("${f.path}.tmp")
        tmp.writeText(arr.toString())
        tmp.renameTo(f)
    }
}
