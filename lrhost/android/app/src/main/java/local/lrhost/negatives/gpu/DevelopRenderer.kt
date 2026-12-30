package local.lrhost.negatives.gpu

import android.content.Context
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES32
import android.opengl.GLSurfaceView
import android.os.Process
import local.lrhost.negatives.engine.ColorSpaceMode
import local.lrhost.negatives.engine.CurveTable
import local.lrhost.negatives.engine.DevelopPlan
import local.lrhost.negatives.engine.Finish
import local.lrhost.negatives.engine.Framing
import local.lrhost.negatives.engine.HardwareProfile
import local.lrhost.negatives.engine.NativeBridge
import local.lrhost.negatives.engine.Pic
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ConcurrentLinkedQueue
import javax.microedition.khronos.opengles.GL10
import kotlin.math.max
import kotlin.math.min

/**
 * 120 Hz Wide-Gamut Display P3 OpenGL ES 3.2 renderer tailored for Pixel 6 Pro's 20-core Mali-G78 MP20 GPU.
 * Bit-exact port of lrhost/native/app/GPU.swift Metal fragment shader:
 * - Zero-copy GL_RGBA16F mipmapped textures straight from native C++ memory
 * - GL_SHADER_STORAGE_BUFFER (SSBO) for 5x4098 1D float tone curves (zero texture-size limit)
 * - Hardware trilinear GL_TEXTURE_3D for DCP HSV tables and Lightroom Film Look 3D LUTs
 * - High-RAM texture pool (up to 768 MiB on Pixel 6 Pro 12 GB RAM) + ADPF frame pacing hints
 */
class DevelopRenderer(private val hw: HardwareProfile) : GLSurfaceView.Renderer {

    data class DrawRequest(
        val photoId: String,
        val plan: DevelopPlan?,
        val cropLeft: Float, val cropTop: Float, val cropRight: Float, val cropBottom: Float,
        val rot: Int,
        val framing: Framing,
        val aspect: Double,
        val zoom: Float = 1f,
        val panX: Float = 0f,
        val panY: Float = 0f,
        val bareNegative: Boolean = false
    )

    private class TexEntry(val id: String, val texId: Int, val w: Int, val h: Int, val level: Int, val bytes: Long, val marks: String)
    private class PendingUpload(val id: String, val pic: Pic, val level: Int, val marks: String)

    @Volatile var currentDraw: DrawRequest? = null
    @Volatile var compareDraw: DrawRequest? = null
    private val pendingUploads = ConcurrentLinkedQueue<PendingUpload>()
    private val pendingDrops = ConcurrentLinkedQueue<String>()
    private val texLock = Any()
    private val texCache = ArrayList<TexEntry>()
    private val lutCache = LinkedHashMap<Any, Int>(16, 0.75f, true)

    private var program = 0
    private var uLoc = -1
    private var rawLoc = -1
    private var hsvLoc = -1
    private var lutLoc = -1
    private var curveTex = 0
    private var curveLoc = -1
    private var dummyTex3d = 0
    private var viewW = 1
    private var viewH = 1
    private var lastPlanIdentity: DevelopPlan? = null
    private var lastFrameStartNs = 0L
    private var fpsCount = 0
    private var fpsWindowStartNs = 0L
    private val curveFloatBuf: ByteBuffer = ByteBuffer.allocateDirect(5 * CurveTable.LEN * 4).order(ByteOrder.nativeOrder())
    private val uniforms = FloatArray(UNIFORMS)
    private var lightLoc = -1
    private var baseLoc = -1
    /** The maps of the light and detail tools on the graphics chip, the newest last. */
    private val finishTex = ArrayList<Pair<Finish, IntArray>>()
    private var blankTex = 0

    /** Show in colour what is pure black or white. */
    @Volatile var clipping = false

    /** marks: the dust and hairs that were left out of this picture */
    fun queueUpload(photoId: String, pic: Pic, level: Int, marks: String = "") {
        pendingUploads.add(PendingUpload(photoId, pic, level, marks))
    }

    /** Which photo the one full-size texture shows, and how its colour was made. */
    @Volatile var fullMade: Pair<String, Int>? = null

    /** Called when Android threw the graphics context away and made a new one: every picture has to be sent again. */
    @Volatile var onContextLost: (() -> Unit)? = null
    private var hadContext = false

    fun hasLevel(photoId: String, minLevel: Int): Boolean = synchronized(texLock) {
        texCache.any { it.id == photoId && it.level >= minLevel }
    }

    /** The dust and hairs that were left out of the picture this photo is drawn from. */
    fun marksOf(photoId: String): String = synchronized(texLock) { texCache.firstOrNull { it.id == photoId }?.marks ?: "" }

    fun dropPhoto(photoId: String) {
        pendingDrops.add(photoId)
    }

    fun clearCache() {
        pendingDrops.add("__ALL__")
    }

    override fun onSurfaceCreated(gl: GL10?, config: javax.microedition.khronos.egl.EGLConfig?) {
        hw.gpuRenderer = GLES32.glGetString(GLES32.GL_RENDERER) ?: "OpenGL ES"
        hw.attachRenderThread(Process.myTid(), hw.displayRefreshHz)

        // the same numbers as in render.c
        val k = NativeBridge.nativeFinishConstants()
        var frag = FRAG_SHADER
        listOf("FLAT", "CONTOUR", "CLUMP", "THIN", "DENSE", "CLEAR").forEachIndexed { i, name -> frag = frag.replace("@$name", String.format(java.util.Locale.ROOT, "%.6f", k[i])) }
        program = linkProgram(VERT_SHADER, frag)
        uLoc = GLES32.glGetUniformLocation(program, "u")
        rawLoc = GLES32.glGetUniformLocation(program, "uRaw")
        hsvLoc = GLES32.glGetUniformLocation(program, "uHsv")
        lutLoc = GLES32.glGetUniformLocation(program, "uLut")
        curveLoc = GLES32.glGetUniformLocation(program, "uCurves")
        lightLoc = GLES32.glGetUniformLocation(program, "uLight")
        baseLoc = GLES32.glGetUniformLocation(program, "uBase")

        // a plain texture: storage buffers need OpenGL ES 3.1, and everything else here works with 3.0
        val bufs = IntArray(1)
        GLES32.glGenTextures(1, bufs, 0)
        curveTex = bufs[0]
        GLES32.glBindTexture(GLES32.GL_TEXTURE_2D, curveTex)
        GLES32.glTexStorage2D(GLES32.GL_TEXTURE_2D, 1, GLES32.GL_R32F, CURVE_ROW, 5 * CurveTable.LEN / CURVE_ROW)
        for (k in intArrayOf(GLES32.GL_TEXTURE_MIN_FILTER, GLES32.GL_TEXTURE_MAG_FILTER)) GLES32.glTexParameteri(GLES32.GL_TEXTURE_2D, k, GLES32.GL_NEAREST)
        for (k in intArrayOf(GLES32.GL_TEXTURE_WRAP_S, GLES32.GL_TEXTURE_WRAP_T)) GLES32.glTexParameteri(GLES32.GL_TEXTURE_2D, k, GLES32.GL_CLAMP_TO_EDGE)

        val tex = IntArray(1)
        GLES32.glGenTextures(1, tex, 0)
        dummyTex3d = tex[0]
        NativeBridge.nativeGlUpload3DLutTex(dummyTex3d, floatArrayOf(0f, 0f, 0f), 1, 1, 1, false)
        val blank = IntArray(2)
        GLES32.glGenTextures(2, blank, 0)
        NativeBridge.nativeGlUploadFinish(0L, blank[0], blank[1])
        blankTex = blank[0]
        finishTex.clear()
        lastPlanIdentity = null
        synchronized(texLock) { texCache.clear(); lutCache.clear() }
        fullMade = null
        if (hadContext) onContextLost?.invoke()
        hadContext = true
    }

    override fun onSurfaceChanged(gl: GL10?, width: Int, height: Int) {
        viewW = max(1, width)
        viewH = max(1, height)
        GLES32.glViewport(0, 0, viewW, viewH)
    }

    override fun onDrawFrame(gl: GL10?) {
        val t0 = System.nanoTime()
        drainQueue()

        GLES32.glDisable(GLES32.GL_SCISSOR_TEST)
        GLES32.glViewport(0, 0, viewW, viewH)
        GLES32.glClearColor(0f, 0f, 0f, 1f)
        GLES32.glClear(GLES32.GL_COLOR_BUFFER_BIT)

        val req = currentDraw ?: return
        val cmp = compareDraw
        if (cmp != null) {
            GLES32.glEnable(GLES32.GL_SCISSOR_TEST)
            val splitHoriz = viewW >= viewH
            if (splitHoriz) {
                val half = max(1, viewW / 2 - 2)
                drawSingle(cmp, 0, 0, half, viewH)
                drawSingle(req, viewW - half, 0, half, viewH)
            } else {
                val half = max(1, viewH / 2 - 2)
                drawSingle(cmp, 0, viewH - half, viewW, half)
                drawSingle(req, 0, 0, viewW, half)
            }
            GLES32.glDisable(GLES32.GL_SCISSOR_TEST)
        } else {
            drawSingle(req, 0, 0, viewW, viewH)
        }

        val dtNs = System.nanoTime() - t0
        hw.reportRenderDurationNs(dtNs)
        val now = System.nanoTime()
        if (fpsWindowStartNs == 0L) fpsWindowStartNs = now
        fpsCount++
        val elapsed = now - fpsWindowStartNs
        if (elapsed >= 500_000_000L) {
            hw.liveFps = fpsCount * 1_000_000_000.0 / elapsed
            fpsCount = 0
            fpsWindowStartNs = now
        }
        lastFrameStartNs = now
    }

    private fun drawSingle(req: DrawRequest, vpX: Int, vpY: Int, vpW: Int, vpH: Int) {
        val plan = req.plan ?: return
        val entry = synchronized(texLock) {
            val idx = texCache.indexOfFirst { it.id == req.photoId }
            if (idx >= 0) {
                val e = texCache.removeAt(idx)
                texCache.add(e)
                e
            } else null
        } ?: return

        GLES32.glViewport(vpX, vpY, vpW, vpH)
        GLES32.glScissor(vpX, vpY, vpW, vpH)
        GLES32.glUseProgram(program)

        if (lastPlanIdentity !== plan) {
            uploadCurves(plan)
            lastPlanIdentity = plan
        }

        java.util.Arrays.fill(uniforms, 0f)
        place(req, entry.w, entry.h, vpW, vpH, uniforms)
        uniforms[14] = plan.e.toFloat()
        uniforms[15] = -0.5f
        uniforms[16] = plan.n[0].toFloat(); uniforms[17] = plan.n[1].toFloat(); uniforms[18] = plan.n[2].toFloat()
        uniforms[19] = plan.amount.toFloat()
        uniforms[25] = if (req.bareNegative) 1f else plan.sat.toFloat()
        for (i in 0..8) uniforms[26 + i] = plan.M[i].toFloat()
        val dispM = (if (hw.wideGamutActive) ColorSpaceMode.P3 else ColorSpaceMode.SRGB).matrixFloat
        for (i in 0..8) uniforms[35 + i] = dispM[i]
        for (i in 0..8) uniforms[44 + i] = plan.to[i].toFloat()
        for (i in 0..8) uniforms[53 + i] = plan.from[i].toFloat()
        uniforms[68] = 1f; uniforms[69] = 1f; uniforms[70] = 1f

        val prof = plan.prof
        var hsvTex = dummyTex3d
        if (plan.hsv != null) {
            uniforms[62] = 1f
            uniforms[63] = if (prof.srgb) 1f else 0f
            uniforms[22] = prof.s.toFloat(); uniforms[23] = prof.h.toFloat(); uniforms[24] = prof.v.toFloat()
            hsvTex = getOrUpload3D(plan.hsv!!, prof.s, prof.h, prof.v, repeatY = true)
        }
        var lutTex = dummyTex3d
        val look = plan.look
        if (look != null && !req.bareNegative) {
            uniforms[64] = 1f
            uniforms[20] = if (look.gamut == 1) 1f else 0f
            uniforms[21] = look.n.toFloat()
            uniforms[66] = look.gamma.toFloat()
            lutTex = getOrUpload3D(look.lut, look.n, look.n, look.n, repeatY = false)
        }
        uniforms[65] = if (!req.bareNegative && plan.main != null) 1f else 0f
        uniforms[67] = if (plan.curve != null) 1f else 0f
        uniforms[71] = if (req.bareNegative) 1f else 0f

        val finish = if (req.bareNegative) null else plan.finish
        val maps = finish?.let(::finishTextures)
        if (finish != null) {
            val f = finish.info
            uniforms[71] = 2f
            uniforms[72] = f[0]; uniforms[73] = f[1]
            for (i in 0..2) uniforms[74 + i] = f[2 + i]
            uniforms[77] = f[5]; uniforms[78] = f[6]; uniforms[79] = f[7]; uniforms[80] = f[8]; uniforms[81] = f[9]; uniforms[90] = f[10]; uniforms[88] = f[11]
            uniforms[86] = 1f; uniforms[87] = 1f
            if (finish.across > 0) { uniforms[82] = 1f / finish.across; uniforms[83] = uniforms[82] * entry.w / max(1, entry.h) }
        }
        uniforms[89] = if (clipping && !req.bareNegative) 1f else 0f

        GLES32.glUniform1fv(uLoc, UNIFORMS, uniforms, 0)

        GLES32.glActiveTexture(GLES32.GL_TEXTURE0)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_2D, entry.texId)
        GLES32.glUniform1i(rawLoc, 0)

        GLES32.glActiveTexture(GLES32.GL_TEXTURE1)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_3D, hsvTex)
        GLES32.glUniform1i(hsvLoc, 1)

        GLES32.glActiveTexture(GLES32.GL_TEXTURE2)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_3D, lutTex)
        GLES32.glUniform1i(lutLoc, 2)

        GLES32.glActiveTexture(GLES32.GL_TEXTURE3)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_2D, curveTex)
        GLES32.glUniform1i(curveLoc, 3)

        GLES32.glActiveTexture(GLES32.GL_TEXTURE4)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_2D, maps?.get(0) ?: blankTex)
        GLES32.glUniform1i(lightLoc, 4)

        GLES32.glActiveTexture(GLES32.GL_TEXTURE5)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_2D, maps?.get(1) ?: blankTex)
        GLES32.glUniform1i(baseLoc, 5)

        GLES32.glDrawArrays(GLES32.GL_TRIANGLE_STRIP, 0, 4)
    }

    private fun finishTextures(f: Finish): IntArray {
        finishTex.firstOrNull { it.first === f }?.let { return it.second }
        // the oldest pair of textures is used again: a slider makes a new map for every step
        val ids = if (finishTex.size >= 4) finishTex.removeAt(0).second else IntArray(2).also { GLES32.glGenTextures(2, it, 0) }
        GLES32.glActiveTexture(GLES32.GL_TEXTURE4)
        NativeBridge.nativeGlUploadFinish(f.ptr, ids[0], ids[1])
        java.lang.ref.Reference.reachabilityFence(f)
        finishTex.add(Pair(f, ids))
        return ids
    }

    private fun uploadCurves(plan: DevelopPlan) {
        val fb = curveFloatBuf.asFloatBuffer()
        fb.clear()
        val zeros = FloatArray(CurveTable.LEN)
        val curves = arrayOf(plan.curve?.data ?: zeros, plan.main?.data ?: zeros, plan.rgb[0].data, plan.rgb[1].data, plan.rgb[2].data)
        for (c in curves) fb.put(c, 0, CurveTable.LEN)
        if (lastPlanIdentity == null) android.util.Log.d("Negatives", "drawing: film ${plan.plain}, table ${plan.look?.n}, gains ${plan.M[0]} ${plan.M[4]} ${plan.M[8]}, curve ${plan.rgb[0].data[0]} ${plan.rgb[0].data[2048]}")
        curveFloatBuf.rewind()
        GLES32.glActiveTexture(GLES32.GL_TEXTURE3)
        GLES32.glBindTexture(GLES32.GL_TEXTURE_2D, curveTex)
        GLES32.glPixelStorei(GLES32.GL_UNPACK_ALIGNMENT, 4)
        GLES32.glTexSubImage2D(GLES32.GL_TEXTURE_2D, 0, 0, 0, CURVE_ROW, 5 * CurveTable.LEN / CURVE_ROW, GLES32.GL_RED, GLES32.GL_FLOAT, curveFloatBuf)
    }

    private fun getOrUpload3D(data: FloatArray, w: Int, h: Int, d: Int, repeatY: Boolean): Int {
        lutCache[data]?.let { return it }
        val ids = IntArray(1)
        GLES32.glGenTextures(1, ids, 0)
        NativeBridge.nativeGlUpload3DLutTex(ids[0], data, w, h, d, repeatY)
        if (lutCache.size >= 16) {
            val oldest = lutCache.entries.first()
            GLES32.glDeleteTextures(1, intArrayOf(oldest.value), 0)
            lutCache.remove(oldest.key)
        }
        lutCache[data] = ids[0]
        return ids[0]
    }

    private fun drainQueue() {
        while (true) {
            val drop = pendingDrops.poll() ?: break
            synchronized(texLock) {
                if (drop == "__ALL__") {
                    texCache.forEach { GLES32.glDeleteTextures(1, intArrayOf(it.texId), 0) }
                    texCache.clear()
                } else {
                    val it = texCache.iterator()
                    while (it.hasNext()) {
                        val e = it.next()
                        if (e.id == drop) { GLES32.glDeleteTextures(1, intArrayOf(e.texId), 0); it.remove() }
                    }
                }
            }
        }
        var uploaded = 0
        while (uploaded < 2) {
            val item = pendingUploads.poll() ?: break
            uploaded++
            val alreadyHigher = synchronized(texLock) { texCache.any { it.id == item.id && (it.level > item.level || (it.level == item.level && item.level != 3 && it.marks == item.marks)) } }
            if (alreadyHigher) { item.pic.close(); continue }
            val ids = IntArray(1)
            GLES32.glGenTextures(1, ids, 0)
            NativeBridge.nativeGlUploadHalfFloatTex(ids[0], item.pic.ptr, item.pic.w, item.pic.h)
            val bytes = (item.pic.w.toLong() * item.pic.h.toLong() * 8L * 4L) / 3L // incl. mipmaps
            val w = item.pic.w; val h = item.pic.h
            item.pic.close()
            synchronized(texLock) {
                val it = texCache.iterator()
                while (it.hasNext()) {
                    val e = it.next()
                    if (e.id == item.id || (item.level == 3 && e.level == 3)) {
                        GLES32.glDeleteTextures(1, intArrayOf(e.texId), 0)
                        it.remove()
                    }
                }
                texCache.add(TexEntry(item.id, ids[0], w, h, item.level, bytes, item.marks))
                var total = texCache.sumOf { if (it.level == 3) 0L else it.bytes }
                val maxEntries = if (hw.tier == HardwareProfile.Tier.PIXEL_PRO_HIGH_RAM) 28 else 12
                while (texCache.size > 1 && (texCache.size > maxEntries || total > hw.previewCacheBytes)) {
                    val evictIdx = texCache.indexOfFirst { it.level != 3 }
                    if (evictIdx < 0 || evictIdx == texCache.lastIndex) break
                    val removed = texCache.removeAt(evictIdx)
                    GLES32.glDeleteTextures(1, intArrayOf(removed.texId), 0)
                    total -= removed.bytes
                }
            }
        }
    }

    private fun compileShader(type: Int, src: String): Int {
        val sh = GLES32.glCreateShader(type)
        GLES32.glShaderSource(sh, src)
        GLES32.glCompileShader(sh)
        val ok = IntArray(1)
        GLES32.glGetShaderiv(sh, GLES32.GL_COMPILE_STATUS, ok, 0)
        if (ok[0] == 0) {
            val log = GLES32.glGetShaderInfoLog(sh)
            GLES32.glDeleteShader(sh)
            error("GLSL compile error: $log")
        }
        return sh
    }

    private fun linkProgram(vs: String, fs: String): Int {
        val v = compileShader(GLES32.GL_VERTEX_SHADER, vs)
        val f = compileShader(GLES32.GL_FRAGMENT_SHADER, fs)
        val p = GLES32.glCreateProgram()
        GLES32.glAttachShader(p, v); GLES32.glAttachShader(p, f)
        GLES32.glLinkProgram(p)
        GLES32.glDeleteShader(v); GLES32.glDeleteShader(f)
        return p
    }

    companion object {
        /** half of CurveTable.LEN: every device can have a texture this wide */
        private const val CURVE_ROW = 2049
        /** Length of u in both shaders. */
        private const val UNIFORMS = 91
        private val TURNS = arrayOf(
            floatArrayOf(1f, 0f, 0f, 1f, 0f, 0f),
            floatArrayOf(0f, 1f, -1f, 0f, 0f, 1f),
            floatArrayOf(-1f, 0f, 0f, -1f, 1f, 1f),
            floatArrayOf(0f, -1f, 1f, 0f, 1f, 0f)
        )

        /** Where the photo sits: u[0..3] its rectangle on screen, u[4..7] the crop, u[8..13] turning and straightening. */
        private fun place(req: DrawRequest, picW: Int, picH: Int, vpW: Int, vpH: Int, u: FloatArray) {
            val cropW = max(1e-4f, req.cropRight - req.cropLeft)
            val cropH = max(1e-4f, req.cropBottom - req.cropTop)
            val srcW = if ((req.rot and 1) == 1) picH * cropH else picW * cropW
            val srcH = if ((req.rot and 1) == 1) picW * cropW else picH * cropH
            val imgAspect = srcW / max(1f, srcH)
            val viewAspect = vpW.toFloat() / max(1f, vpH.toFloat())
            var rw: Float; var rh: Float
            if (imgAspect > viewAspect) {
                rw = 1f; rh = viewAspect / imgAspect
            } else {
                rh = 1f; rw = imgAspect / viewAspect
            }
            val z = req.zoom.coerceIn(1f, 12f)
            rw *= z; rh *= z
            val rx = (1f - rw) * 0.5f + req.panX / max(1f, vpW.toFloat())
            val ry = (1f - rh) * 0.5f + req.panY / max(1f, vpH.toFloat())

            u[0] = 2f * rx - 1f
            u[1] = 1f - 2f * ry
            u[2] = 2f * rw
            u[3] = -2f * rh
            u[4] = req.cropLeft
            u[5] = req.cropTop
            u[6] = req.cropRight
            u[7] = req.cropBottom

            val t = TURNS[req.rot and 3]
            if (req.framing.isIdentity) {
                for (i in 0..5) u[8 + i] = t[i]
            } else {
                val map = req.framing.mapping(req.aspect)
                for (row in 0..1) {
                    val x = t[row * 2]; val y = t[row * 2 + 1]
                    val a = x * map.a.toFloat() + y * map.c.toFloat()
                    val b = x * map.b.toFloat() + y * map.d.toFloat()
                    u[8 + 2 * row] = a
                    u[9 + 2 * row] = b
                    u[12 + row] = 0.5f * (1f - a - b)
                }
            }
        }

        /** The spot of the uncropped photo (0..1) under a point of the screen, or null beside the photo. */
        fun photoPoint(req: DrawRequest, picW: Int, picH: Int, vpW: Int, vpH: Int, x: Float, y: Float): Pair<Double, Double>? {
            if (picW <= 0 || picH <= 0 || vpW <= 0 || vpH <= 0) return null
            val u = FloatArray(14)
            place(req, picW, picH, vpW, vpH, u)
            val qx = (2f * x / vpW - 1f - u[0]) / u[2]
            val qy = (1f - 2f * y / vpH - u[1]) / u[3]
            if (qx < 0f || qx > 1f || qy < 0f || qy > 1f) return null
            val a = u[8] * qx + u[9] * qy + u[12]
            val b = u[10] * qx + u[11] * qy + u[13]
            return Pair(
                (u[4] + (u[6] - u[4]) * a).toDouble().coerceIn(0.0, 1.0),
                (u[5] + (u[7] - u[5]) * b).toDouble().coerceIn(0.0, 1.0)
            )
        }

        /** The same without its limits: also beside the photo, for the dots of a dodge or burn. */
        fun photoPlace(req: DrawRequest, picW: Int, picH: Int, vpW: Int, vpH: Int, x: Float, y: Float): Pair<Double, Double>? {
            if (picW <= 0 || picH <= 0 || vpW <= 0 || vpH <= 0) return null
            val u = FloatArray(14)
            place(req, picW, picH, vpW, vpH, u)
            val qx = (2f * x / vpW - 1f - u[0]) / u[2]
            val qy = (1f - 2f * y / vpH - u[1]) / u[3]
            val a = u[8] * qx + u[9] * qy + u[12]
            val b = u[10] * qx + u[11] * qy + u[13]
            return Pair((u[4] + (u[6] - u[4]) * a).toDouble(), (u[5] + (u[7] - u[5]) * b).toDouble())
        }

        /** Where a place of the uncropped photo (0..1) is on the screen: the other way round from [photoPoint]. */
        fun viewPoint(req: DrawRequest, picW: Int, picH: Int, vpW: Int, vpH: Int, x: Double, y: Double): Pair<Float, Float>? {
            if (picW <= 0 || picH <= 0 || vpW <= 0 || vpH <= 0) return null
            val u = FloatArray(14)
            place(req, picW, picH, vpW, vpH, u)
            val a = (x.toFloat() - u[4]) / (u[6] - u[4]) - u[12]
            val b = (y.toFloat() - u[5]) / (u[7] - u[5]) - u[13]
            val det = u[8] * u[11] - u[9] * u[10]
            if (det == 0f) return null
            val qx = (u[11] * a - u[9] * b) / det
            val qy = (u[8] * b - u[10] * a) / det
            return Pair((u[0] + u[2] * qx + 1f) * 0.5f * vpW, (1f - u[1] - u[3] * qy) * 0.5f * vpH)
        }

        /** How much of the picture's width (as it lies on the sensor) one pixel of the screen covers. */
        fun perPixel(req: DrawRequest, picW: Int, picH: Int, vpW: Int, vpH: Int): Double {
            if (picW <= 0 || picH <= 0 || vpW <= 0 || vpH <= 0) return 0.0
            val u = FloatArray(14)
            place(req, picW, picH, vpW, vpH, u)
            val across = if ((req.rot and 1) == 1) -u[3] * 0.5 * vpH else u[2] * 0.5 * vpW
            return if (across > 0) (u[6] - u[4]) / across else 0.0
        }

        private const val VERT_SHADER = """#version 300 es
precision highp float;
uniform float u[91];
out vec2 vUv;
void main() {
    vec2 q = vec2(float(gl_VertexID & 1), float(gl_VertexID >> 1));
    gl_Position = vec4(u[0] + u[2] * q.x, u[1] + u[3] * q.y, 0.0, 1.0);
    vec2 a = vec2(u[8] * q.x + u[9] * q.y, u[10] * q.x + u[11] * q.y) + vec2(u[12], u[13]);
    vUv = mix(vec2(u[4], u[5]), vec2(u[6], u[7]), a);
}
"""

        private const val FRAG_SHADER = """#version 300 es
precision highp float;
precision highp sampler2D;
precision highp sampler3D;
in vec2 vUv;
out vec4 fragColor;
uniform float u[91];
uniform sampler2D uRaw;
uniform sampler3D uHsv;
uniform sampler3D uLut;
uniform sampler2D uLight; // dodge, burn and vignette: stops of light per colour
uniform sampler2D uBase; // how bright the surroundings are
uniform highp sampler2D uCurves; // the curves one after the other, two rows of 2049 each
float t(int n) { return texelFetch(uCurves, ivec2(n % 2049, n / 2049), 0).r; }

vec3 E(vec3 x) {
    vec3 hi = 1.055 * pow(max(x, vec3(1e-9)), vec3(1.0 / 2.4)) - 0.055;
    vec3 lo = 12.92 * x;
    return mix(hi, lo, lessThanEqual(x, vec3(0.0031308)));
}
vec3 L(vec3 x) {
    vec3 hi = pow((x + 0.055) / 1.055, vec3(2.4));
    vec3 lo = x / 12.92;
    return mix(hi, lo, lessThanEqual(x, vec3(0.04045)));
}
float T(int k, float x) {
    float cx = clamp(x, 0.0, 1.0) * 4096.0;
    int i = int(cx);
    int base = k * 4098 + i;
    float a = t(base);
    return a + (t(base + 1) - a) * (cx - float(i));
}
vec3 tone(int k, vec3 c) {
    float a = max(c.r, max(c.g, c.b));
    float b = min(c.r, min(c.g, c.b));
    float d = a - b;
    float fa = T(k, a);
    float fb = T(k, b);
    return fb + (c - b) * (d > 1e-7 ? (fa - fb) / d : 0.0);
}
vec3 E_romm(vec3 x) {
    vec3 hi = pow(max(x, vec3(1e-9)), vec3(1.0 / 1.8));
    vec3 lo = 16.0 * max(x, vec3(0.0));
    return mix(hi, lo, lessThan(x, vec3(1.0 / 512.0)));
}
vec3 L_romm(vec3 x) {
    vec3 hi = pow(max(x, vec3(1e-9)), vec3(1.8));
    vec3 lo = max(x, vec3(0.0)) / 16.0;
    return mix(hi, lo, lessThan(x, vec3(16.0 / 512.0)));
}
vec3 ge(vec3 x, int g) {
    if (g == 0) return x;
    if (g == 2) return E_romm(x);
    if (g == 3) return pow(max(x, vec3(1e-9)), vec3(1.0 / 2.2));
    return E(x);
}
vec3 gd(vec3 x, int g) {
    if (g == 0) return x;
    if (g == 2) return L_romm(x);
    if (g == 3) return pow(max(x, vec3(1e-9)), vec3(2.2));
    return L(x);
}
vec3 m3(int o, vec3 v) {
    return vec3(
        u[o+0]*v.x + u[o+1]*v.y + u[o+2]*v.z,
        u[o+3]*v.x + u[o+4]*v.y + u[o+5]*v.z,
        u[o+6]*v.x + u[o+7]*v.y + u[o+8]*v.z
    );
}

// Light and detail tools, the same sums as in render.c: they change the light through the film before the colour table
float lg(vec3 c) { return log2(max(dot(c, vec3(0.3, 0.6, 0.1)), 1e-4)); }
/* what one pixel differs from the pixels around it; r: how far to look, in pixels of the full-size file; one: such a pixel in the texture. y: how much of a contour is here */
vec2 around(vec2 uv, vec3 gain, float c, float r, vec2 one) {
    float a = r;
    float b = r * 0.5;
    if (r >= 2.0) { a = floor(r + 0.5); b = floor(b + 0.5); }
    float v[9];
    float sum = 0.0;
    for (int j = 0; j < 3; j++) for (int i = 0; i < 3; i++) {
        vec2 o = vec2(float(i - 1), float(j - 1));
        float w = (i == 1 ? 2.0 : 1.0) * (j == 1 ? 2.0 : 1.0);
        float far = lg(texture(uRaw, uv + o * a * one, u[15]).rgb * gain);
        float near = i == 1 && j == 1 ? c : lg(texture(uRaw, uv + o * b * one, u[15]).rgb * gain);
        v[3 * j + i] = far;
        sum += w * (far + near);
    }
    float hf = c - sum / 32.0;
    float gx = (v[2] + v[5] + v[8] - v[0] - v[3] - v[6]) / 3.0;
    float gy = (v[6] + v[7] + v[8] - v[0] - v[1] - v[2]) / 3.0;
    return vec2(hf / (1.0 + abs(hf) * 1.6), smoothstep(@FLAT, @CONTOUR, sqrt(gx * gx + gy * gy)));
}

void main() {
    vec3 sampled = texture(uRaw, vUv, u[15]).rgb * vec3(u[68], u[69], u[70]);
    if (u[71] > 1.5) {
        vec2 q = (vUv - vec2(u[84], u[85])) / vec2(u[86], u[87]);
        vec2 one = vec2(u[82], u[83]);
        vec3 grey = vec3(u[74], u[75], u[76]);
        vec3 gain = vec3(u[26], u[30], u[34]);
        vec3 film = vec3(u[68], u[69], u[70]) * gain;
        float l0 = lg(sampled * gain);
        float d = 0.0;
        if (one.x > 0.0 && u[80] != 0.0) { vec2 h = around(vUv, film, l0, u[88], one); d += 2.2 * u[80] * h.x * h.y; }
        if (one.x > 0.0 && (u[81] != 0.0 || u[90] != 0.0)) {
            vec2 h = around(vUv, film, l0, @CLUMP, one);
            float a = (u[81] > 0.0 ? 1.2 : 0.95) * u[81] - u[90] * @THIN * smoothstep(@DENSE, @CLEAR, l0 - h.x);
            d += max(a, -0.95) * h.x * (1.0 - h.y);
        }
        if (u[73] > 0.5) {
            vec2 ab = texture(uBase, q).rg;
            float near = ab.x * l0 + ab.y;
            float e = l0 - near;
            d += (u[77] > 0.0 ? 0.8 : 0.65) * u[77] * e / (1.0 + abs(e) * 0.8) - 0.5 * u[78] * (near - u[79]);
        }
        vec3 l = u[72] > 0.5 ? texture(uLight, q).rgb : vec3(0.0);
        sampled *= exp2(l + d * grey);
    }
    vec3 c = clamp(m3(26, min(sampled, vec3(u[16], u[17], u[18]))) * u[14], 0.0, 1.0);
    if (u[25] >= 0.0 && u[25] != 1.0) { // before any curve, as in render.c
        vec3 y3 = vec3(0.28804, 0.711874, 0.000086);
        float y = dot(c, y3);
        c = max(y + clamp(u[25] * (c - y), y3 - 1.0, 1.0 - y3), 0.0);
    }
    if (u[62] > 0.5) {
        float X = max(c.r, max(c.g, c.b));
        float d = X - min(c.r, min(c.g, c.b));
        float h = d > 0.0 ? (X == c.r ? (c.g - c.b) / d : (X == c.g ? 2.0 + (c.b - c.r) / d : 4.0 + (c.r - c.g) / d)) : 0.0;
        if (h < 0.0) h += 6.0;
        float S = X > 0.0 ? d / X : 0.0;
        float v = u[63] > 0.5 ? E(vec3(X)).r : X;
        vec3 D = vec3(u[22], u[23], u[24]);
        vec3 q = texture(uHsv, vec3((S * (D.x - 1.0) + 0.5) / D.x, h / 6.0 + 0.5 / D.y, (v * (D.z - 1.0) + 0.5) / D.z)).rgb;
        h = mod(h + q.r / 60.0 + 6.0, 6.0);
        S = clamp(S * q.g, 0.0, 1.0);
        v = clamp(v * q.b, 0.0, 1.0);
        if (u[63] > 0.5) v = L(vec3(v)).r;
        vec3 k = clamp(abs(mod(h + vec3(0.0, 4.0, 2.0), 6.0) - 3.0) - 1.0, 0.0, 1.0);
        c = v * mix(vec3(1.0), k, S);
    }
    if (u[67] > 0.5) c = tone(0, c);
    c = E(c);
    if (u[71] != 1.0) {
        if (u[65] > 0.5) c = tone(1, c);
        c = vec3(T(2, c.r), T(3, c.g), T(4, c.b));
        if (u[25] < 0.0) c = E(vec3(dot(L(c), vec3(0.28804, 0.711874, 0.000086)))); // black and white
        if (u[64] > 0.5) {
            int g = int(u[66] + 0.5);
            float N = u[21];
            vec3 v = m3(44, L(c));
            vec3 q = clamp(v, 0.0, 1.0);
            vec3 i = ge(q, g);
            vec3 r = texture(uLut, (i.bgr * (N - 1.0) + 0.5) / N).rgb;
            vec3 y = gd(clamp(i + u[19] * (r - i), 0.0, 1.0), g);
            c = E(clamp(m3(53, y + u[20] * (v - q)), 0.0, 1.0));
        }
    }
    vec3 end = E(clamp(m3(35, L(c)), 0.0, 1.0));
    if (u[89] > 0.5) { // what has no detail left
        if (max(end.r, max(end.g, end.b)) > 0.9979) end = vec3(1.0, 0.16, 0.12);
        else if (max(end.r, max(end.g, end.b)) < 0.0021) end = vec3(0.15, 0.35, 1.0);
    }
    fragColor = vec4(end, 1.0);
}
"""
    }
}

/** Custom GLSurfaceView configured for 120 Hz LTPO OLED + Wide-Gamut Display P3 on Pixel 6 Pro. */
class DevelopSurfaceView(context: Context, private val hw: HardwareProfile) : GLSurfaceView(context) {
    val renderer = DevelopRenderer(hw)

    init {
        setEGLContextClientVersion(3)
        setEGLConfigChooser(8, 8, 8, 8, 0, 0)
        setEGLWindowSurfaceFactory(WideGamutSurfaceFactory(hw))
        setRenderer(renderer)
        renderMode = RENDERMODE_WHEN_DIRTY
    }

    override fun surfaceCreated(holder: android.view.SurfaceHolder) {
        super.surfaceCreated(holder)
        runCatching {
            val hz = hw.displayRefreshHz.coerceIn(60f, 120f)
            holder.surface.setFrameRate(hz, android.view.Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
        }
    }
}

private class WideGamutSurfaceFactory(private val hw: HardwareProfile) : GLSurfaceView.EGLWindowSurfaceFactory {
    companion object {
        private const val EGL_GL_COLORSPACE_KHR = 0x309D
        private const val EGL_GL_COLORSPACE_DISPLAY_P3_PASSTHROUGH_EXT = 0x3490
        private const val EGL_GL_COLORSPACE_DISPLAY_P3_EXT = 0x3363
    }

    override fun createWindowSurface(
        egl: javax.microedition.khronos.egl.EGL10,
        display: javax.microedition.khronos.egl.EGLDisplay,
        config: javax.microedition.khronos.egl.EGLConfig,
        nativeWindow: Any
    ): javax.microedition.khronos.egl.EGLSurface? {
        val exts = egl.eglQueryString(display, 0x3055) ?: "" // EGL_EXTENSIONS
        val p3Attr = when {
            exts.contains("EGL_EXT_gl_colorspace_display_p3_passthrough") ->
                intArrayOf(EGL_GL_COLORSPACE_KHR, EGL_GL_COLORSPACE_DISPLAY_P3_PASSTHROUGH_EXT, 0x3038)
            exts.contains("EGL_EXT_gl_colorspace_display_p3") ->
                intArrayOf(EGL_GL_COLORSPACE_KHR, EGL_GL_COLORSPACE_DISPLAY_P3_EXT, 0x3038)
            else -> null
        }
        if (p3Attr != null) {
            val s = egl.eglCreateWindowSurface(display, config, nativeWindow, p3Attr)
            if (s != null && s != javax.microedition.khronos.egl.EGL10.EGL_NO_SURFACE) {
                hw.wideGamutActive = true
                return s
            }
        }
        hw.wideGamutActive = false
        return egl.eglCreateWindowSurface(display, config, nativeWindow, null)
    }

    override fun destroySurface(
        egl: javax.microedition.khronos.egl.EGL10,
        display: javax.microedition.khronos.egl.EGLDisplay,
        surface: javax.microedition.khronos.egl.EGLSurface
    ) {
        egl.eglDestroySurface(display, surface)
    }
}
