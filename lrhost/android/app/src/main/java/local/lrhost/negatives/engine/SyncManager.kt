package local.lrhost.negatives.engine

import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.util.Base64
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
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

    /** Real-time Server-Sent Events stream from Mini PC (/sync/events) with immediate cancellation support. */
    suspend fun streamEvents(onConnected: (Boolean) -> Unit, onEvent: suspend (JSONObject) -> Unit) =
        withContext(Dispatchers.IO) {
            val base = baseUrl()
            if (!base.startsWith("http://") && !base.startsWith("https://")) return@withContext
            val req = Request.Builder()
                .url("$base/sync/events")
                .header("Accept", "text/event-stream")
                .header("Cache-Control", "no-cache")
                .header("X-Client-Id", clientId)
                .get()
                .build()
            val call = NativeBridge.sseClient.newCall(req)
            val handle = currentCoroutineContext()[Job]?.invokeOnCompletion { call.cancel() }
            try {
                call.execute().use { resp ->
                    if (resp.code != 200) error("SSE HTTP ${resp.code}")
                    val stream = resp.body?.byteStream() ?: error("Empty SSE stream")
                    onConnected(true)
                    BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { reader ->
                        while (currentCoroutineContext().isActive) {
                            val line = reader.readLine() ?: break
                            if (!line.startsWith("data: ")) continue
                            val evt = runCatching { JSONObject(line.substring(6)) }.getOrNull() ?: continue
                            if (evt.optString("sender") == clientId) continue
                            onEvent(evt)
                        }
                    }
                }
            } finally {
                handle?.dispose()
                onConnected(false)
            }
        }

    suspend fun uploadRaw(rollId: String, name: String, file: File) = withContext(Dispatchers.IO) {
        val url = baseUrl() + "/sync/raw?roll=${urlEnc(rollId)}&name=${urlEnc(name)}"
        val req = Request.Builder()
            .url(url)
            .header("Cache-Control", "no-cache")
            .post(file.asRequestBody(OCTET_MT))
            .build()
        val code = NativeBridge.transferClient.newCall(req).execute().use { it.code }
        if (code != 200 && code != 409) error("$name could not be sent (HTTP $code)")
    }

    suspend fun uploadThumb(rollId: String, name: String, jpeg: ByteArray) = withContext(Dispatchers.IO) {
        runCatching {
            val url = baseUrl() + "/sync/thumb?roll=${urlEnc(rollId)}&name=${urlEnc(name)}"
            val req = Request.Builder().url(url).post(jpeg.toRequestBody(JPEG_MT)).build()
            NativeBridge.httpClient.newCall(req).execute().close()
        }
    }

    suspend fun fetchPositivePreviews(rollId: String): Map<String, ByteArray>? = withContext(Dispatchers.IO) {
        val (code, data) = runCatching { request("GET", "/sync/previews?roll=${urlEnc(rollId)}&invert=1") }.getOrNull()
            ?: return@withContext null
        if (code != 200) return@withContext null
        val obj = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull() ?: return@withContext null
        val out = LinkedHashMap<String, ByteArray>()
        for (k in obj.keys()) {
            val b64 = obj.optString(k, "")
            if (b64.isNotEmpty()) runCatching { out[k] = Base64.getMimeDecoder().decode(b64) }
        }
        out
    }

    suspend fun downloadRaw(rollId: String, name: String, dest: File, onProgress: ((Long, Long) -> Unit)? = null) =
        withContext(Dispatchers.IO) {
            val url = baseUrl() + "/sync/raw?roll=${urlEnc(rollId)}&name=${urlEnc(name)}"
            dest.parentFile?.mkdirs()
            val part = File(dest.parentFile, ".${dest.name}.part")
            var lastErr: Throwable = Exception("Download failed")
            for (attempt in 0..2) {
                if (attempt > 0) kotlinx.coroutines.delay(attempt * 1500L)
                try {
                    val req = Request.Builder().url(url).header("Accept-Encoding", "identity").get().build()
                    NativeBridge.transferClient.newCall(req).execute().use { resp ->
                        if (resp.code == 404) throw IllegalStateException("Mini PC does not have $name")
                        if (resp.code != 200) error("HTTP ${resp.code}")
                        val expected = resp.body?.contentLength() ?: -1L
                        val input = resp.body?.byteStream() ?: error("Empty response")
                        var got = 0L
                        FileOutputStream(part).use { out ->
                            val buf = ByteArray(128 * 1024)
                            while (true) {
                                val r = input.read(buf)
                                if (r <= 0) break
                                out.write(buf, 0, r)
                                got += r
                                onProgress?.invoke(got, expected)
                            }
                        }
                        if (got <= 0 || (expected > 0 && got != expected)) error("Download was cut short")
                        if (dest.exists()) dest.delete()
                        if (!part.renameTo(dest)) error("Could not finalize ${dest.name}")
                        return@withContext
                    }
                } catch (e: IllegalStateException) {
                    part.delete()
                    throw e
                } catch (e: Throwable) {
                    part.delete()
                    lastErr = e
                }
            }
            throw lastErr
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
