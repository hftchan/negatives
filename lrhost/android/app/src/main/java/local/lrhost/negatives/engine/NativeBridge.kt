package local.lrhost.negatives.engine

import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

data class NetReply(val code: Int, val data: ByteArray)

/** Native half-float RGBA image allocated in C++ off-heap memory (bypasses Android JVM heap cap!). */
class Pic private constructor(ptr: Long, val w: Int, val h: Int) : Closeable {
    private val addr = AtomicLong(ptr)
    val ptr: Long get() = addr.get()
    val bytes: Int get() = w * h * 8

    fun readBytes(): ByteArray? {
        val p = ptr
        return if (p != 0L) NativeBridge.nativePicReadBytes(p, bytes) else null
    }

    override fun close() {
        val p = addr.getAndSet(0L)
        if (p != 0L) NativeBridge.nativePicFree(p)
    }

    @Suppress("deprecation")
    protected fun finalize() {
        close()
    }

    companion object {
        fun take(ptr: Long, w: Int, h: Int): Pic = Pic(ptr, w, h)
        fun fromBytes(bytes: ByteArray, w: Int, h: Int): Pic? {
            if (w <= 0 || h <= 0 || bytes.size != w * h * 8) return null
            val ptr = NativeBridge.nativePicFromBytes(bytes)
            return if (ptr != 0L) Pic(ptr, w, h) else null
        }
    }
}

object NativeBridge {
    @Volatile var loaded: Boolean = false
        private set

    init {
        try {
            System.loadLibrary("negatives_jni")
            loaded = true
        } catch (_: UnsatisfiedLinkError) {
            // Pure JVM unit tests run without Android .so loaded
            loaded = false
        }
    }

    val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(120, TimeUnit.SECONDS)
        .writeTimeout(180, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()

    val transferClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(180, TimeUnit.SECONDS)
        .writeTimeout(300, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()

    val sseClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(20, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()

    /** Called by net.c over JNI for https:// Mini PC URLs. */
    @JvmStatic
    fun httpCallback(method: String, url: String, body: ByteArray?): Array<Any?> {
        return try {
            val reqBuilder = Request.Builder().url(url).header("Cache-Control", "no-cache")
            val reqBody = body?.toRequestBody("application/octet-stream".toMediaType())
            when (method.uppercase()) {
                "POST" -> reqBuilder.post(reqBody ?: ByteArray(0).toRequestBody(null))
                "PUT" -> reqBuilder.put(reqBody ?: ByteArray(0).toRequestBody(null))
                "HEAD" -> reqBuilder.head()
                else -> reqBuilder.get()
            }
            httpClient.newCall(reqBuilder.build()).execute().use { resp ->
                arrayOf(resp.code, resp.body?.bytes() ?: ByteArray(0))
            }
        } catch (_: Throwable) {
            arrayOf(0, null)
        }
    }

    /** Called by net.c over JNI for streaming HTTPS file downloads. */
    @JvmStatic
    fun fileDownloadCallback(url: String, toPath: String): Int {
        return try {
            val dest = File(toPath)
            dest.parentFile?.mkdirs()
            val part = File("$toPath.part")
            val req = Request.Builder().url(url).header("Accept-Encoding", "identity").get().build()
            transferClient.newCall(req).execute().use { resp ->
                if (resp.code != 200) return 0
                val expected = resp.body?.contentLength() ?: -1L
                val stream = resp.body?.byteStream() ?: return 0
                var written = 0L
                FileOutputStream(part).use { out ->
                    val buf = ByteArray(128 * 1024)
                    while (true) {
                        val r = stream.read(buf)
                        if (r <= 0) break
                        out.write(buf, 0, r)
                        written += r
                    }
                }
                if (written <= 0 || (expected > 0 && written != expected)) {
                    part.delete()
                    return 0
                }
                if (dest.exists()) dest.delete()
                if (part.renameTo(dest)) 1 else { part.delete(); 0 }
            }
        } catch (_: Throwable) {
            File("$toPath.part").delete()
            0
        }
    }

    // ---- JNI Native Declarations ----
    @JvmStatic external fun nativeSetCores(n: Int)
    @JvmStatic external fun nativeBenchMemcpy(bytes: Long, iters: Int): Double
    @JvmStatic external fun nativePageSize(): Int

    /** Where the measured dust and faulty pixels of the rolls are; every photo opened after this is corrected. */
    @JvmStatic external fun nativeCalDir(dir: String)
    @JvmStatic external fun nativeRawOpen(path: String): Array<Any?>
    @JvmStatic external fun nativeScanReport(handle: Long, quality: Int): IntArray?
    /** From now on this open photo is without the dust and hairs in the text; "" gives the scan back. */
    @JvmStatic external fun nativeRawMarks(handle: Long, text: String): Int
    @JvmStatic external fun nativeRawClose(handle: Long)
    @JvmStatic external fun nativeRawShrink(handle: Long, crop: IntArray, maxLong: Int): LongArray?
    @JvmStatic external fun nativePicShrink(ptr: Long, w: Int, h: Int, maxLong: Int): LongArray?
    @JvmStatic external fun nativePicFree(ptr: Long)
    @JvmStatic external fun nativePicReadBytes(ptr: Long, bytes: Int): ByteArray?
    @JvmStatic external fun nativePicFromBytes(bytes: ByteArray): Long
    @JvmStatic external fun nativeHalfPixelAvg(ptr: Long, w: Int, h: Int, x: Double, y: Double): FloatArray?
    @JvmStatic external fun nativeRawPack(handle: Long, tw: Int, th: Int): Array<Any?>?
    @JvmStatic external fun nativeRawFullHalf(handle: Long, best: Int, crop: IntArray): LongArray?

    @JvmStatic external fun nativeSpline(pts: DoubleArray): FloatArray
    @JvmStatic external fun nativeRenderPic(
        picPtr: Long, pw: Int, ph: Int, x0: Int, y0: Int, cw: Int, ch: Int, outW: Int, outH: Int,
        scalars: FloatArray, ints: IntArray,
        curve: FloatArray?, main: FloatArray?, r: FloatArray, g: FloatArray, b: FloatArray,
        hsv: FloatArray?, lut: FloatArray?,
        spaceM: FloatArray?, spaceCurve: Int, bits: Int, stride: Int, finish: Long
    ): ByteArray?

    @JvmStatic external fun nativeAnalyzeFilmLab(
        picPtr: Long, pw: Int, ph: Int, x0: Int, y0: Int, cw: Int, ch: Int, outW: Int, outH: Int,
        scalars: FloatArray, ints: IntArray,
        curve: FloatArray?, main: FloatArray?, r: FloatArray, g: FloatArray, b: FloatArray,
        hsv: FloatArray?, lut: FloatArray?,
        quantiles: DoubleArray
    ): DoubleArray?

    @JvmStatic external fun nativeDevelop(
        handle: Long, best: Int, crop: IntArray, rot: Int, outW: Int, outH: Int,
        sharpen: Float, spaceM: FloatArray, spaceCurve: Int, bits: Int, stride: Int,
        scalars: FloatArray, ints: IntArray,
        curve: FloatArray?, main: FloatArray?, r: FloatArray, g: FloatArray, b: FloatArray,
        hsv: FloatArray?, lut: FloatArray?,
        film: DoubleArray?, tools: String?, area: IntArray, box: FloatArray
    ): ByteArray?

    @JvmStatic external fun nativeDevelopUltraHdr(
        handle: Long, best: Int, crop: IntArray, rot: Int, outW: Int, outH: Int,
        sharpen: Float, spaceM: FloatArray, spaceCurve: Int,
        scalars: FloatArray, ints: IntArray,
        curve: FloatArray?, main: FloatArray?, r: FloatArray, g: FloatArray, b: FloatArray,
        hsv: FloatArray?, lut: FloatArray?,
        film: DoubleArray?, tools: String?, area: IntArray, box: FloatArray
    ): Array<Any?>?

    @JvmStatic external fun nativeIcc(matrix: FloatArray, curve: Int, name: String): ByteArray?

    @JvmStatic external fun nativeWriteTiff(
        fd: Int, pixels: ByteArray, w: Int, h: Int, bits: Int, lzw: Boolean,
        icc: ByteArray?, make: String, model: String, date: String
    ): Boolean

    @JvmStatic external fun nativeEncodeJxl(
        rgb: ByteArray, w: Int, h: Int, bits: Int, distance: Float, lossless: Boolean, effort: Int,
        icc: ByteArray?, exif: ByteArray?
    ): ByteArray?

    // Film Lab 2 (native/c/film.c, used through Film.kt)
    @JvmStatic external fun nativeFilmScan(ptr: Long, w: Int, h: Int, crop: FloatArray?): ByteArray?
    @JvmStatic external fun nativeFilmScanSize(): Int
    @JvmStatic external fun nativeFilmLearn(scans: Array<ByteArray>, cameras: IntArray, known: DoubleArray?, rolls: IntArray?, times: DoubleArray?): DoubleArray?
    @JvmStatic external fun nativeFilmBake(values: DoubleArray, tools: String, n: Int, gain: FloatArray): FloatArray?
    @JvmStatic external fun nativeFilmCurve(): FloatArray
    @JvmStatic external fun nativeFilmGrey(values: DoubleArray, density: FloatArray): DoubleArray?
    @JvmStatic external fun nativeFilmStyles(bw: Boolean): Array<String>?
    @JvmStatic external fun nativeFilmStyle(values: DoubleArray, i: Int): DoubleArray?
    @JvmStatic external fun nativeFilmRenew(values: DoubleArray): DoubleArray?
    @JvmStatic external fun nativeFilmMatch(values: DoubleArray, from: DoubleArray): DoubleArray?

    // Curves, mixer, light and detail (native/c/tools.c)
    @JvmStatic external fun nativeToolsCurve(tools: String, which: Int, n: Int): FloatArray?
    @JvmStatic external fun nativeFinishConstants(): FloatArray
    @JvmStatic external fun nativeFinish(values: DoubleArray, tools: String, picPtr: Long, w: Int, h: Int, crop: FloatArray): Long
    @JvmStatic external fun nativeFinishFree(finish: Long)
    @JvmStatic external fun nativeFinishInfo(finish: Long): FloatArray?
    @JvmStatic external fun nativeGlUploadFinish(finish: Long, lightTex: Int, baseTex: Int)
    @JvmStatic external fun nativeHistogram(
        picPtr: Long, w: Int, h: Int, crop: FloatArray, spaceM: FloatArray, spaceCurve: Int, finish: Long,
        scalars: FloatArray, ints: IntArray,
        curve: FloatArray?, main: FloatArray?, r: FloatArray, g: FloatArray, b: FloatArray,
        hsv: FloatArray?, lut: FloatArray?
    ): FloatArray?

    // Which way is up, what you changed, where a film ends (native/c/orient.c, used through state/Smart.kt)
    @JvmStatic external fun nativeOrientOpen(assets: android.content.res.AssetManager): Long
    @JvmStatic external fun nativeOrientLook(net: Long, rgba: ByteArray, w: Int, h: Int): FloatArray?
    @JvmStatic external fun nativeOrientRoll(logs: FloatArray, hand: ByteArray): ByteArray?
    @JvmStatic external fun nativePositive(rgba: ByteArray, w: Int, h: Int): FloatArray?
    @JvmStatic external fun nativeTouched(settings: String, temperature: Double, tint: Double): Int
    @JvmStatic external fun nativeFilmParts(film: IntArray, mark: ByteArray): IntArray?

    @JvmStatic external fun nativeInflate(data: ByteArray): ByteArray?

    @JvmStatic external fun nativeSetRoot(root: String)
    @JvmStatic external fun nativeReal(path: String): String?
    @JvmStatic external fun nativeLuaOpen(hostCallback: Any)
    @JvmStatic external fun nativeLuaEval(src: String): String
    @JvmStatic external fun nativeLuaClose()

    @JvmStatic external fun nativeMagickStart()
    @JvmStatic external fun nativeMagickRun(args: Array<String>): Array<Any?>
    @JvmStatic external fun nativeMagickForget(key: String)

    @JvmStatic external fun nativeNetStart(data: String, server: String, local: Int): Int
    @JvmStatic external fun nativeNetServer(): String
    @JvmStatic external fun nativeNetSet(addr: String): Int
    @JvmStatic external fun nativeNetOffline(on: Int)
    @JvmStatic external fun nativeNetIsOffline(): Int
    @JvmStatic external fun nativeNetCached(path: String): Int
    @JvmStatic external fun nativeNetGet(path: String): Array<Any?>
    @JvmStatic external fun nativeNetState(): Array<Any?>
    @JvmStatic external fun nativeNetLater(path: String, key: String, body: ByteArray): Int
    @JvmStatic external fun nativeNetPost(path: String, body: ByteArray): Array<Any?>
    @JvmStatic external fun nativeNetFlush()

    @JvmStatic external fun nativeGlUploadHalfFloatTex(texId: Int, picPtr: Long, w: Int, h: Int)
    @JvmStatic external fun nativeGlUpload3DLutTex(texId: Int, rgb: FloatArray, w: Int, h: Int, d: Int, repeatY: Boolean)

    fun toReply(arr: Array<Any?>): NetReply {
        val code = (arr.getOrNull(0) as? Int) ?: 0
        val data = (arr.getOrNull(1) as? ByteArray) ?: ByteArray(0)
        return NetReply(code, data)
    }
}
