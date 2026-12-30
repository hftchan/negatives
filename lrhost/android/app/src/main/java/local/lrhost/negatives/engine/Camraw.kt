package local.lrhost.negatives.engine

import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.*

// Develop settings + camera profile -> the numbers and tables the C and OpenGL ES 3.2 renderers use.
// Bit-exact port of lrhost/native/engine/Camraw.swift.

fun inv3(m: DoubleArray): DoubleArray {
    fun c(i: Int, j: Int, k: Int, l: Int) = m[i] * m[j] - m[k] * m[l]
    val r = doubleArrayOf(
        c(4, 8, 5, 7), c(2, 7, 1, 8), c(1, 5, 2, 4),
        c(5, 6, 3, 8), c(0, 8, 2, 6), c(2, 3, 0, 5),
        c(3, 7, 4, 6), c(1, 6, 0, 7), c(0, 4, 1, 3)
    )
    val d = m[0] * r[0] + m[1] * r[3] + m[2] * r[6]
    return DoubleArray(9) { r[it] / d }
}

fun mul3(a: DoubleArray, b: DoubleArray): DoubleArray {
    val r = DoubleArray(9)
    for (i in 0..2) for (j in 0..2) {
        var t = 0.0
        for (k in 0..2) t += a[3 * i + k] * b[3 * k + j]
        r[3 * i + j] = t
    }
    return r
}

fun mv3(m: DoubleArray, v: DoubleArray): DoubleArray = doubleArrayOf(
    m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
    m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
    m[6] * v[0] + m[7] * v[1] + m[8] * v[2]
)

enum class ColorSpaceMode(val id: String, val title: String, val curve: Int) {
    SRGB("sRGB", "sRGB", 0),
    P3("Display P3", "Display P3", 0),
    ADOBE("AdobeRGB", "Adobe RGB", 1),
    PRO_PHOTO("ProPhotoRGB", "ProPhoto RGB", 2);

    val matrix: DoubleArray
        get() = when (this) {
            PRO_PHOTO -> doubleArrayOf(1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0)
            else -> mul3(xyzMatrix, FROM_PP)
        }

    val matrixFloat: FloatArray get() = FloatArray(9) { matrix[it].toFloat() }

    val xyzMatrix: DoubleArray
        get() = when (this) {
            SRGB -> doubleArrayOf(3.1338561, -1.6168667, -0.4906146, -0.9787684, 1.9161415, 0.0334540, 0.0719453, -0.2289914, 1.4052427)
            ADOBE -> doubleArrayOf(1.9624274, -0.6105343, -0.3413404, -0.9787684, 1.9161415, 0.0334540, 0.0286869, -0.1406752, 1.3487655)
            P3 -> doubleArrayOf(2.4040448, -0.9898658, -0.3976292, -0.8422267, 1.7988438, 0.0160386, 0.0482051, -0.0974288, 1.2737690)
            PRO_PHOTO -> TO_PP
        }

    companion object {
        val TO_PP = doubleArrayOf(1.3459433, -0.2556075, -0.0511118, -0.5445989, 1.5081673, 0.0205351, 0.0, 0.0, 1.2118128)
        val FROM_PP = inv3(TO_PP)
        fun fromId(s: String?): ColorSpaceMode = entries.firstOrNull { it.id == s || it.name == s } ?: P3
    }
}

class CurveTable(val data: FloatArray) {
    fun at(x: Double): Double {
        val cx = when {
            x <= 0.0 -> 0.0
            x >= 1.0 -> N.toDouble()
            else -> x * N
        }
        val i = cx.toInt()
        return data[i] + (data[i + 1] - data[i]) * (cx - i)
    }

    companion object {
        const val N = 4096
        const val LEN = 4098
        val IDENTITY = fromFunction { it }

        fun fromFunction(f: (Double) -> Double): CurveTable {
            val a = FloatArray(LEN)
            for (i in 0 until LEN) a[i] = f(min(i.toDouble() / N, 1.0)).toFloat()
            return CurveTable(a)
        }

        fun fromSpline(pts: DoubleArray): CurveTable {
            if (NativeBridge.loaded) return CurveTable(NativeBridge.nativeSpline(pts))
            return CurveTable(pureKotlinSpline(pts))
        }

        /** Pure Kotlin fallback matching nr_spline (used for JVM unit tests without .so). */
        fun pureKotlinSpline(pts: DoubleArray): FloatArray {
            val out = FloatArray(LEN)
            val n = min(pts.size / 2, 256)
            if (n <= 0) {
                for (i in 0 until LEN) out[i] = min(1f, i.toFloat() / N)
                return out
            }
            val x = DoubleArray(n) { pts[2 * it] / 255.0 }
            val y = DoubleArray(n) { pts[2 * it + 1] / 255.0 }
            val m = DoubleArray(n)
            if (n > 2) {
                val u = DoubleArray(n)
                val q = DoubleArray(n)
                for (i in 1 until n - 1) {
                    val dx0 = x[i] - x[i - 1]
                    val dx1 = x[i + 1] - x[i]
                    val dx2 = x[i + 1] - x[i - 1]
                    if (dx0 <= 1e-9 || dx1 <= 1e-9 || dx2 <= 1e-9) continue
                    val sig = dx0 / dx2
                    val p = sig * m[i - 1] + 2.0
                    m[i] = (sig - 1.0) / p
                    val rhs = (y[i + 1] - y[i]) / dx1 - (y[i] - y[i - 1]) / dx0
                    u[i] = (6.0 * rhs / dx2 - sig * u[i - 1]) / p
                    q[i] = 1.0
                }
                for (i in n - 2 downTo 1) {
                    if (q[i] > 0) m[i] = m[i] * m[i + 1] + u[i]
                }
            }
            var seg = 0
            for (i in 0 until LEN) {
                val xv = min(1.0, i.toDouble() / N)
                val v = when {
                    xv <= x[0] -> y[0]
                    xv >= x[n - 1] -> y[n - 1]
                    else -> {
                        while (seg < n - 2 && x[seg + 1] < xv) seg++
                        val h = x[seg + 1] - x[seg]
                        if (h <= 1e-9) y[seg]
                        else {
                            val a = (x[seg + 1] - xv) / h
                            val b = (xv - x[seg]) / h
                            a * y[seg] + b * y[seg + 1] + ((a * a * a - a) * m[seg] + (b * b * b - b) * m[seg + 1]) * (h * h) / 6.0
                        }
                    }
                }
                out[i] = v.coerceIn(0.0, 1.0).toFloat()
            }
            return out
        }

        private val cacheLock = Any()
        private val splineCache = LinkedHashMap<String, CurveTable>(64, 0.75f, true)

        fun cachedSpline(pts: DoubleArray): CurveTable {
            val key = pts.joinToString(",")
            synchronized(cacheLock) {
                splineCache[key]?.let { return it }
            }
            val t = fromSpline(pts)
            synchronized(cacheLock) {
                if (splineCache.size >= 64) splineCache.remove(splineCache.keys.first())
                splineCache[key] = t
            }
            return t
        }

        fun compose(inputs: List<CurveTable>): CurveTable {
            if (inputs.isEmpty()) return IDENTITY
            if (inputs.size == 1) return inputs[0]
            return fromFunction { x -> inputs.fold(x) { acc, tbl -> tbl.at(acc) } }
        }
    }
}

// Robertson colour temperature & tint (DNG SDK)
private val ROB = doubleArrayOf(
    0.0, 0.18006, 0.26352, -0.24341, 10.0, 0.18066, 0.26589, -0.25479, 20.0, 0.18133, 0.26846, -0.26876,
    30.0, 0.18208, 0.27119, -0.28539, 40.0, 0.18293, 0.27407, -0.30470, 50.0, 0.18388, 0.27709, -0.32675,
    60.0, 0.18494, 0.28021, -0.35156, 70.0, 0.18611, 0.28342, -0.37915, 80.0, 0.18740, 0.28668, -0.40955,
    90.0, 0.18880, 0.28997, -0.44278, 100.0, 0.19032, 0.29326, -0.47888, 125.0, 0.19462, 0.30141, -0.58204,
    150.0, 0.19962, 0.30921, -0.70471, 175.0, 0.20525, 0.31647, -0.84901, 200.0, 0.21142, 0.32312, -1.0182,
    225.0, 0.21807, 0.32909, -1.2168, 250.0, 0.22511, 0.33439, -1.4512, 275.0, 0.23247, 0.33904, -1.7298,
    300.0, 0.24010, 0.34308, -2.0637, 325.0, 0.24792, 0.34655, -2.4681, 350.0, 0.25591, 0.34951, -2.9641,
    375.0, 0.26400, 0.35200, -3.5814, 400.0, 0.27218, 0.35407, -4.3633, 425.0, 0.28039, 0.35577, -5.3762,
    450.0, 0.28863, 0.35714, -6.7262, 475.0, 0.29685, 0.35823, -8.5955, 500.0, 0.30505, 0.35907, -11.324,
    525.0, 0.31320, 0.35968, -15.628, 550.0, 0.32129, 0.36011, -23.325, 575.0, 0.32931, 0.36038, -40.770,
    600.0, 0.33724, 0.36051, -116.45
)
private const val NR_ROB = 31
private fun dir(t: Double): DoubleArray { val h = hypot(1.0, t); return doubleArrayOf(1.0 / h, t / h) }

fun tt2xy(T: Double, tint: Double): DoubleArray {
    val r = 1e6 / T
    val off = tint / -3000.0
    var i = 0
    while (i < NR_ROB - 2 && r >= ROB[4 * (i + 1)]) i++
    val a0 = ROB[4 * i]; val a1 = ROB[4 * i + 1]; val a2 = ROB[4 * i + 2]; val a3 = ROB[4 * i + 3]
    val b0 = ROB[4 * (i + 1)]; val b1 = ROB[4 * (i + 1) + 1]; val b2 = ROB[4 * (i + 1) + 2]; val b3 = ROB[4 * (i + 1) + 3]
    val f = (b0 - r) / (b0 - a0)
    var u = a1 * f + b1 * (1 - f)
    var v = a2 * f + b2 * (1 - f)
    val p = dir(a3); val q = dir(b3)
    val ex = p[0] * f + q[0] * (1 - f); val ey = p[1] * f + q[1] * (1 - f)
    val h = hypot(ex, ey)
    u += ex / h * off; v += ey / h * off
    return doubleArrayOf(1.5 * u / (u - 4 * v + 2), v / (u - 4 * v + 2))
}

fun xy2tt(xy: DoubleArray): DoubleArray {
    val x = xy[0]; val y = xy[1]
    val u = 2 * x / (1.5 - x + 6 * y)
    val v = 3 * y / (1.5 - x + 6 * y)
    var last = 0.0
    for (i in 1 until NR_ROB) {
        val r0 = ROB[4 * i]; val r1 = ROB[4 * i + 1]; val r2 = ROB[4 * i + 2]; val r3 = ROB[4 * i + 3]
        val d = dir(r3)
        var dt = -(u - r1) * d[1] + (v - r2) * d[0]
        if (dt <= 0 || i == NR_ROB - 1) {
            dt = -min(dt, 0.0)
            val q0 = ROB[4 * (i - 1)]; val q1 = ROB[4 * (i - 1) + 1]; val q2 = ROB[4 * (i - 1) + 2]; val q3 = ROB[4 * (i - 1) + 3]
            val f = if (i == 1) 0.0 else dt / (last + dt)
            val p = dir(q3)
            val ex = p[0] * f + d[0] * (1 - f); val ey = p[1] * f + d[1] * (1 - f)
            val h = hypot(ex, ey)
            val uu = u - (q1 * f + r1 * (1 - f)); val vv = v - (q2 * f + r2 * (1 - f))
            return doubleArrayOf(1e6 / (q0 * f + r0 * (1 - f)), (uu * ex + vv * ey) / h * -3000.0)
        }
        last = dt
    }
    return doubleArrayOf(5000.0, 0.0)
}

private fun xyToXyz(p: DoubleArray) = doubleArrayOf(p[0] / p[1], 1.0, (1.0 - p[0] - p[1]) / p[1])
private val BR = doubleArrayOf(0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296)
private val INV_BR = inv3(BR)
private fun adaptD50(w: DoubleArray): DoubleArray {
    val a = mv3(BR, doubleArrayOf(0.9642, 1.0, 0.8249))
    val b = mv3(BR, w)
    val diag = doubleArrayOf(a[0] / b[0], 0.0, 0.0, 0.0, a[1] / b[1], 0.0, 0.0, 0.0, a[2] / b[2])
    return mul3(INV_BR, mul3(diag, BR))
}

internal fun ByteArray.u16LE(o: Int): Int = (this[o].toInt() and 0xFF) or ((this[o + 1].toInt() and 0xFF) shl 8)
internal fun ByteArray.u32LE(o: Int): Int = u16LE(o) or (u16LE(o + 2) shl 16)
internal fun ByteArray.f32LE(o: Int): Float = Float.fromBits(u32LE(o))
internal fun ByteArray.i32LE(o: Int): Double = u32LE(o).toDouble()

class SharedDcpBlobs(val raw: List<ByteArray>) {
    private val curves = HashMap<Int, CurveTable>()
    private val cubes = HashMap<Int, FloatArray>()

    @Synchronized fun curve(idx: Int): CurveTable? {
        curves[idx]?.let { return it }
        if (idx !in raw.indices) return null
        val d = raw[idx]
        val n = d.size / 4
        if (n < 4) return null
        val c = DoubleArray(n) { d.f32LE(4 * it).toDouble() }
        val t = CurveTable.fromFunction { x ->
            var i = 0
            while (i < c.size - 4 && x > c[i + 2]) i += 2
            c[i + 1] + (c[i + 3] - c[i + 1]) * (x - c[i]) / (c[i + 2] - c[i])
        }
        curves[idx] = t
        return t
    }

    @Synchronized fun cube(idx: Int, minCount: Int): FloatArray? {
        cubes[idx]?.let { return it }
        if (idx !in raw.indices) return null
        val d = raw[idx]
        val n = d.size / 4
        if (n < minCount) return null
        val f = FloatArray(n) { d.f32LE(4 * it) }
        cubes[idx] = f
        return f
    }
}

class CameraProfile {
    data class Tag(val type: Int, val count: Int, val data: ByteArray)
    val tags = HashMap<Int, Tag>()
    var cm: Array<DoubleArray> = arrayOf(DoubleArray(9), DoubleArray(9))
    var curve: CurveTable? = null
    var baselineExposure: Double = 0.0
    var h: Int = 0; var s: Int = 0; var v: Int = 0
    var hsv: FloatArray? = null
    var srgb: Boolean = false
    var camera: String = ""
    private var temperatures = Pair(2850.0, 6500.0)

    class FourChannelException : Exception("This camera uses a four-channel profile. Negatives currently supports RGB profiles.")

    constructor(d: ByteArray) {
        val sizes = intArrayOf(0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8)
        if (d.size <= 10) error("The camera profile is damaged")
        val n = d.u16LE(8)
        if (d.size < 10 + 12 * n) error("The camera profile is damaged")
        for (i in 0 until n) {
            val o = 10 + 12 * i
            val t = d.u16LE(o); val y = d.u16LE(o + 2); val c = d.u32LE(o + 4)
            if (y >= 13) continue
            val z = sizes[y] * c
            val p = if (z > 4) d.u32LE(o + 8) else o + 8
            if (p < 0 || p + z > d.size) error("The camera profile is damaged")
            tags[t] = Tag(y, c, d.copyOfRange(p, p + z))
        }
        decodeTags(null, emptyMap())
    }

    constructor(packTags: JSONArray, shared: SharedDcpBlobs) {
        val bidx = HashMap<Int, Int>()
        for (i in 0 until packTags.length()) {
            val a = packTags.optJSONArray(i) ?: continue
            if (a.length() != 4) continue
            val t = a.optInt(0, -1); val y = a.optInt(1, -1); val c = a.optInt(2, -1)
            if (t < 0 || y < 0 || c < 0) continue
            val v3 = a.opt(3)
            when (v3) {
                is Number -> {
                    val bi = v3.toInt()
                    if (bi in shared.raw.indices) { tags[t] = Tag(y, c, shared.raw[bi]); bidx[t] = bi }
                }
                is String -> {
                    val bytes = java.util.Base64.getMimeDecoder().decode(v3)
                    tags[t] = Tag(y, c, bytes)
                }
            }
        }
        decodeTags(shared, bidx)
    }

    constructor(synthesizedCamera: String, camXYZ: DoubleArray, template: CameraProfile?) {
        if (camXYZ.size != 9 || camXYZ.all { abs(it) <= 1e-6 }) error("No valid cam_xyz matrix")
        camera = synthesizedCamera
        val d65ToD50 = adaptD50(doubleArrayOf(0.95047, 1.0, 1.08883))
        val cmD50 = mul3(camXYZ, inv3(d65ToD50))
        cm = arrayOf(cmD50, cmD50)
        if (template != null) {
            curve = template.curve; h = template.h; s = template.s; v = template.v; hsv = template.hsv; srgb = template.srgb
            for (t in intArrayOf(50940, 50981, 50982, 51108)) template.tags[t]?.let { tags[t] = it }
        }
    }

    private fun decodeTags(shared: SharedDcpBlobs?, blobIdx: Map<Int, Int>) {
        fun rat(t: Int): DoubleArray {
            val g = tags[t] ?: error("Invalid camera calibration data")
            if ((g.type != 10 && g.type != 5) || g.count <= 0 || g.count != g.data.size / 8) error("Invalid camera calibration data")
            return DoubleArray(g.count) {
                val v = g.data.i32LE(8 * it) / g.data.i32LE(8 * it + 4)
                if (!v.isFinite()) error("Invalid camera calibration value")
                v
            }
        }
        fun fl(t: Int): FloatArray {
            val g = tags[t] ?: return FloatArray(0)
            return FloatArray(g.count) { g.data.f32LE(4 * it) }
        }
        camera = tags[50708]?.data?.let { b ->
            val zero = b.indexOf(0)
            String(if (zero >= 0) b.copyOf(zero) else b, Charsets.UTF_8)
        } ?: ""
        if (tags[50721]?.count == 12 || tags[50722]?.count == 12) throw FourChannelException()
        val a = rat(50721)
        val b = if (tags[50722] == null) a else rat(50722)
        if (a.size != 9 || b.size != 9) error("The camera profile has no RGB colour matrix")
        cm = arrayOf(a, b)
        val t1 = tags[50778]; val t2 = tags[50779]
        if (t1 != null && t1.data.size == 2 && t2 != null && t2.data.size == 2) {
            val lo = KELVIN[t1.data.u16LE(0)]; val hi = KELVIN[t2.data.u16LE(0)]
            if (lo != null && hi != null) temperatures = Pair(lo, hi)
        }
        if (tags[51109] != null) baselineExposure = rat(51109)[0]
        val biCurve = blobIdx[50940]
        if (shared != null && biCurve != null) {
            curve = shared.curve(biCurve)
        } else {
            val c = fl(50940)
            if (c.size >= 4) {
                curve = CurveTable.fromFunction { x ->
                    var i = 0
                    while (i < c.size - 4 && x > c[i + 2]) i += 2
                    (c[i + 1] + (c[i + 3] - c[i + 1]) * (x - c[i]) / (c[i + 2] - c[i])).toDouble()
                }
            }
        }
        val gHsv = tags[50981]
        if (gHsv != null && tags[50982] != null) {
            h = gHsv.data.u32LE(0); s = gHsv.data.u32LE(4); v = gHsv.data.u32LE(8)
            if (s > 1) {
                val biHsv = blobIdx[50982]
                hsv = if (shared != null && biHsv != null) shared.cube(biHsv, h * s * v * 3)
                else fl(50982).takeIf { it.size >= h * s * v * 3 }
            }
            srgb = tags[51108]?.let { it.data.u32LE(0) == 1 } ?: false
        }
    }

    fun cmFor(xy: DoubleArray): DoubleArray {
        val (a, b) = temperatures
        if (tags[50722] == null || a == b) return cm[0]
        val t = xy2tt(xy)[0]
        val g = ((1.0 / t - 1.0 / b) / (1.0 / a - 1.0 / b)).coerceIn(0.0, 1.0)
        return DoubleArray(9) { cm[0][it] * g + cm[1][it] * (1.0 - g) }
    }

    fun neutral2xy(n: DoubleArray): DoubleArray {
        var xy = doubleArrayOf(0.3457, 0.3585)
        repeat(30) {
            val x = mv3(inv3(cmFor(xy)), n)
            val sum = x[0] + x[1] + x[2]
            val q = doubleArrayOf(x[0] / sum, x[1] / sum)
            if (abs(q[0] - xy[0]) + abs(q[1] - xy[1]) < 1e-7) return q
            xy = q
        }
        return xy
    }

    companion object {
        private val KELVIN = mapOf(
            1 to 5500.0, 2 to 4150.0, 3 to 2850.0, 4 to 5500.0, 9 to 5500.0, 10 to 6500.0, 11 to 7500.0,
            12 to 6400.0, 13 to 5050.0, 14 to 4150.0, 15 to 3525.0, 16 to 2925.0, 17 to 2850.0, 18 to 5500.0,
            19 to 6500.0, 20 to 5500.0, 21 to 6500.0, 22 to 7500.0, 23 to 5000.0, 24 to 3200.0
        )
    }
}

fun settingNum(s: JSONObject, k: String, def: Double = 0.0): Double {
    val v = s.opt(k) ?: return def
    return when (v) {
        is Number -> v.toDouble()
        is String -> v.toDoubleOrNull() ?: def
        else -> def
    }
}

fun flatCurve(arr: JSONArray?): DoubleArray {
    if (arr == null) return DoubleArray(0)
    val out = ArrayList<Double>(arr.length() * 2)
    for (i in 0 until arr.length()) {
        val v = arr.opt(i)
        when (v) {
            is Number -> out.add(v.toDouble())
            is String -> v.split(",").forEach { part -> out.add(part.trim().toDoubleOrNull() ?: 0.0) }
            else -> out.add(0.0)
        }
    }
    return out.toDoubleArray()
}

fun wholeImageMask(m: JSONObject?): Boolean {
    if (m == null) return false
    if (m.has("CorrectionActive") && !m.optBoolean("CorrectionActive", true)) return false
    val masks = m.optJSONArray("CorrectionMasks") ?: return false
    if (masks.length() != 1) return false
    val m0 = masks.optJSONObject(0) ?: return false
    if (m0.has("MaskActive") && !m0.optBoolean("MaskActive", true)) return false
    val r = m0.optJSONObject("CorrectionRangeMask") ?: return false
    return r.optDouble("Type", 0.0) == 2.0 && r.optString("LumRange", "").startsWith("0.000000 0.000000 1.000000 1.000000")
}

private val RGB_NAMES = arrayOf("Red", "Green", "Blue")

private fun channelTables(s: JSONObject): List<List<CurveTable>> {
    val masks = ArrayList<JSONObject>()
    val rawMasks = s.optJSONArray("MaskGroupBasedCorrections")
    if (rawMasks != null) {
        for (i in 0 until rawMasks.length()) {
            val m = rawMasks.optJSONObject(i)
            if (wholeImageMask(m)) masks.add(m!!)
        }
    }
    return RGB_NAMES.map { k ->
        val list = ArrayList<CurveTable>()
        val mainArr = s.optJSONArray("ToneCurvePV2012$k")
        if (mainArr != null && mainArr.length() > 0) list.add(CurveTable.cachedSpline(flatCurve(mainArr)))
        for (mk in masks) {
            val ca = mk.optJSONArray("${k}Curve")
            if (ca != null && ca.length() > 0) list.add(CurveTable.cachedSpline(flatCurve(ca)))
        }
        list
    }
}

fun whiteXY(p: CameraProfile, neutral: DoubleArray, s: JSONObject): DoubleArray {
    return if (s.optString("WhiteBalance", "As Shot") != "As Shot" && settingNum(s, "Temperature") > 0) {
        tt2xy(settingNum(s, "Temperature"), settingNum(s, "Tint"))
    } else p.neutral2xy(neutral)
}

fun lookId(s: JSONObject): String {
    val l = s.optJSONObject("Look") ?: return ""
    val u = l.optString("UUID", ""); if (u.isNotEmpty()) return u
    val rt = l.optJSONObject("Parameters")?.optString("RGBTable", "") ?: ""; if (rt.isNotEmpty()) return rt
    return l.optString("Name", "")
}

fun cropBox(s: JSONObject): DoubleArray {
    val b = doubleArrayOf(
        settingNum(s, "CropLeft", 0.0),
        settingNum(s, "CropTop", 0.0),
        settingNum(s, "CropRight", 1.0),
        settingNum(s, "CropBottom", 1.0)
    )
    if (!b.all { it.isFinite() }) return doubleArrayOf(0.0, 0.0, 1.0, 1.0)
    val c = DoubleArray(4) { b[it].coerceIn(0.0, 1.0) }
    return if (c[0] < c[2] && c[1] < c[3]) c else doubleArrayOf(0.0, 0.0, 1.0, 1.0)
}

fun isConvertedCurve(c: DoubleArray): Boolean = c.size > 4 || (c.firstOrNull() ?: 0.0) > 0.0

fun isConvertedSnap(snap: String): Boolean {
    val idx = snap.indexOf("ToneCurvePV2012Red\"]={")
    if (idx < 0) return false
    val start = idx + "ToneCurvePV2012Red\"]={".length
    val end = snap.indexOf('}', start)
    if (end < 0) return false
    val vals = snap.substring(start, end).split(",").mapNotNull { it.substringAfterLast('=').trim().toDoubleOrNull() }
    return isConvertedCurve(vals.toDoubleArray())
}

// Camera Calibration, measured on Camera Raw 18.7 by the RAWmakase project (MIT, licenses/RAWmakase.txt).
// Per slider (red hue, red saturation, green, blue) at -100, -50, 50, 100: what each output channel gains from red (a) and blue (b); green balances them, so grey stays grey.
private val calRows = arrayOf(doubleArrayOf(0.0257, -0.1685, 0.2119, 0.0985, -0.0398, -0.2825, 0.004, -0.0857, 0.1019, 0.0506, -0.0145, -0.1443, -0.0446, 0.0866, -0.1087, -0.0354, 0.0326, 0.1309, -0.0738, 0.1752, -0.2156, -0.0786, 0.0518, 0.2664),
    doubleArrayOf(-0.196, 0.2131, 0.2123, 0.0576, 0.0569, -0.3492, -0.1063, 0.1054, 0.1039, 0.0329, 0.0339, -0.1763, 0.0643, -0.1029, -0.1085, -0.0169, -0.0148, 0.1614, 0.1455, -0.206, -0.2114, -0.0375, -0.0406, 0.3279),
    doubleArrayOf(-0.2924, 0.0345, -0.0296, -0.1393, 0.0177, 0.3133, -0.155, 0.016, -0.0179, -0.0669, 0.015, 0.1557, 0.1194, -0.0144, 0.0137, 0.081, 0.003, -0.1671, 0.2611, -0.0265, 0.0288, 0.1568, -0.005, -0.3291),
    doubleArrayOf(-0.3696, 0.0381, 0.0365, 0.0095, 0.0117, -0.3949, -0.192, 0.0186, 0.0163, 0.0087, 0.0112, -0.1985, 0.1531, -0.0175, -0.0208, 0.0067, 0.0082, 0.1843, 0.3272, -0.0335, -0.0377, 0.0124, 0.0064, 0.3774),
    doubleArrayOf(0.3445, -0.0652, 0.0068, -0.6632, 0.3938, -0.0512, 0.1616, -0.0324, 0.0038, -0.3225, 0.1996, -0.0282, -0.2003, 0.0306, -0.0067, 0.3409, -0.1808, 0.0048, -0.3802, 0.0665, -0.0078, 0.6706, -0.3789, 0.0161),
    doubleArrayOf(-0.403, 0.0028, 0.0029, 0.3526, 0.3545, -0.0531, -0.2086, 0.0006, 0.0, 0.1795, 0.1817, -0.0305, 0.1706, 0.0007, -0.0031, -0.1633, -0.1654, 0.0116, 0.3629, -0.0002, -0.0044, -0.3399, -0.3308, 0.0325))

/** The plug-in's colour models (Basic, Frontier, Noritsu) are made of these: a matrix for linear sRGB primaries. */
fun calibration(s: JSONObject): DoubleArray? {
    val m = doubleArrayOf(1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0)
    var any = false
    listOf("RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation").forEachIndexed { i, k ->
        val v = (settingNum(s, k, 0.0) / 100.0).coerceIn(-1.0, 1.0)
        if (v == 0.0 || v.isNaN()) return@forEachIndexed
        any = true
        val x = kotlin.math.abs(v) * 2
        val far = if (v < 0) 0 else 3
        val near = if (v < 0) 1 else 2
        fun at(q: Int): Double { val n = calRows[i][6 * near + q]; return if (x <= 1) n * x else n * (2 - x) + calRows[i][6 * far + q] * (x - 1) }
        for (r in 0..2) { val a = at(r); val b = at(3 + r); m[3 * r] += a; m[3 * r + 1] -= a + b; m[3 * r + 2] += b }
    }
    return if (any) m else null
}

class DevelopPlan(val prof: CameraProfile, neutral: DoubleArray, settings: JSONObject, chosen: FilmLook?, fine: Boolean = false) {
    val look: FilmLook?
    /** Film Lab 2: camera colour -> density -> one colour table; the camera profile is not used. */
    val plain: Boolean
    val n: DoubleArray
    val M: DoubleArray
    val e: Double
    val main: CurveTable?
    val rgb: Array<CurveTable>
    val sat: Double
    val amount: Double
    val to: DoubleArray
    val from: DoubleArray

    val curve: CurveTable? get() = if (plain) null else prof.curve
    val hsv: FloatArray? get() = if (plain) null else prof.hsv

    /** The Film Lab 2 recipe this plan prints with. */
    val film: FilmPrint?
    /** The light and detail tools, once a picture of this photo was measured for them. */
    @Volatile var finish: Finish? = null

    // Packed JNI arrays ready for zero-overhead native calls
    val jniScalars: FloatArray
    val jniInts: IntArray

    init {
        val recipe = FilmPrint.of(settings)
        val steps = if (fine) 97 else if (recipe != null && recipe.look == FilmPrint.Look.ACCURATE && !recipe.bw) 49 else 33
        val print = recipe?.bake(steps)
        plain = print != null
        film = if (plain) recipe else null
        if (print != null) {
            val g = print.first
            fun one() = doubleArrayOf(1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0)
            n = doubleArrayOf(1e6, 1e6, 1e6)
            M = doubleArrayOf(g[0].toDouble(), 0.0, 0.0, 0.0, g[1].toDouble(), 0.0, 0.0, 0.0, g[2].toDouble())
            e = 1.0; sat = 1.0; amount = 1.0
            main = null
            rgb = Array(3) { FilmPrint.curve }
            look = FilmLook(print.second, steps)
            to = one(); from = one()
        } else {
            look = chosen
            amount = settings.optJSONObject("Look")?.optDouble("Amount", 1.0) ?: 1.0
            val xy = whiteXY(prof, neutral, settings)
            val cMat = prof.cmFor(xy)
            val rawN = mv3(cMat, xyToXyz(xy))
            val mx = rawN.max()
            n = DoubleArray(3) { rawN[it] / mx }
            val m = mul3(ColorSpaceMode.TO_PP, mul3(adaptD50(xyToXyz(xy)), inv3(cMat)))
            val w = mv3(m, n)
            val bal = DoubleArray(9) { m[it] / w[it / 3] }
            val cal = calibration(settings)
            M = if (cal == null) bal else {
                val p = mul3(ColorSpaceMode.TO_PP, inv3(ColorSpaceMode.SRGB.xyzMatrix))
                mul3(mul3(p, mul3(cal, inv3(p))), bal)
            }

            val tc = flatCurve(settings.optJSONArray("ToneCurvePV2012"))
            val mains = ArrayList<CurveTable>()
            if (tc.isNotEmpty() && !tc.contentEquals(doubleArrayOf(0.0, 0.0, 255.0, 255.0))) {
                mains.add(CurveTable.cachedSpline(tc))
            }
            val rawMasks = settings.optJSONArray("MaskGroupBasedCorrections")
            if (rawMasks != null) {
                for (i in 0 until rawMasks.length()) {
                    val mk = rawMasks.optJSONObject(i)
                    if (wholeImageMask(mk)) {
                        val mc = flatCurve(mk!!.optJSONArray("MainCurve"))
                        if (mc.isNotEmpty() && !mc.contentEquals(doubleArrayOf(0.0, 0.0, 255.0, 255.0))) {
                            mains.add(CurveTable.cachedSpline(mc))
                        }
                    }
                }
            }
            main = if (mains.isEmpty()) null else CurveTable.compose(mains)
            val chs = channelTables(settings)
            rgb = Array(3) { CurveTable.compose(chs[it]) }
            e = 2.0.pow(prof.baselineExposure + settingNum(settings, "Exposure2012", 0.0))
            sat = if (settings.optBoolean("ConvertToGrayscale", false)) -1.0 // black and white
            else (1.0 + settingNum(settings, "Saturation", 0.0) / 100.0).coerceIn(0.0, 2.0)

            val prim = if (look != null) {
                when (look.prim) {
                    0 -> ColorSpaceMode.SRGB.xyzMatrix
                    1 -> ColorSpaceMode.ADOBE.xyzMatrix
                    else -> ColorSpaceMode.TO_PP
                }
            } else ColorSpaceMode.TO_PP
            to = mul3(prim, ColorSpaceMode.FROM_PP)
            from = inv3(to)
        }

        jniScalars = FloatArray(33).apply {
            this[0] = n[0].toFloat(); this[1] = n[1].toFloat(); this[2] = n[2].toFloat()
            for (i in 0..8) this[3 + i] = M[i].toFloat()
            this[12] = e.toFloat()
            this[13] = sat.toFloat()
            this[14] = amount.toFloat()
            for (i in 0..8) this[15 + i] = to[i].toFloat()
            for (i in 0..8) this[24 + i] = from[i].toFloat()
        }
        jniInts = intArrayOf(
            if (hsv != null) prof.h else 0,
            if (hsv != null) prof.s else 0,
            if (hsv != null) prof.v else 0,
            if (prof.srgb) 1 else 0,
            look?.n ?: 0,
            look?.gamma ?: 0,
            look?.gamut ?: 0
        )
    }
}

data class Pixels(val w: Int, val h: Int, val data: ByteArray)

fun renderPic(im: Pic, plan: DevelopPlan, b: DoubleArray, size: Pair<Int, Int>?, space: ColorSpaceMode, stride: Int = 4): Pixels {
    val x0 = min(im.w - 1, (b[0] * im.w).toInt())
    val y0 = min(im.h - 1, (b[1] * im.h).toInt())
    val cw = max(1, (b[2] * im.w).toInt() - x0)
    val ch = max(1, (b[3] * im.h).toInt() - y0)
    val f = if (size != null) min(1.0, min(size.first.toDouble() / cw, size.second.toDouble() / ch)) else 1.0
    val outW = max(1, floor(cw * f + 0.5).toInt())
    val outH = max(1, floor(ch * f + 0.5).toInt())
    val finish = plan.finish ?: plan.film?.finish(im, b, im.w)
    val bytes = NativeBridge.nativeRenderPic(
        im.ptr, im.w, im.h, x0, y0, cw, ch, outW, outH,
        plan.jniScalars, plan.jniInts,
        plan.curve?.data, plan.main?.data, plan.rgb[0].data, plan.rgb[1].data, plan.rgb[2].data,
        plan.hsv, plan.look?.lut,
        if (space == ColorSpaceMode.PRO_PHOTO) null else space.matrixFloat, space.curve, 8, stride, finish?.ptr ?: 0L
    ) ?: ByteArray(outW * outH * stride)
    java.lang.ref.Reference.reachabilityFence(finish)
    return Pixels(outW, outH, bytes)
}

/** Fold whole-picture mask curves into the main channel curves for DNG compatibility. */
fun mergeCurves(s: JSONObject): JSONObject {
    val masks = s.optJSONArray("MaskGroupBasedCorrections") ?: return s
    if (masks.length() == 0) return s
    for (i in 0 until masks.length()) {
        val m = masks.optJSONObject(i) ?: return s
        if (!wholeImageMask(m) || (m.optJSONArray("MainCurve")?.length() ?: 0) > 0) return s
    }
    val r = JSONObject(s.toString())
    r.put("MaskGroupBasedCorrections", JSONArray())
    val ch = channelTables(s)
    for (c in 0..2) {
        val k = RGB_NAMES[c]
        fun f(x: Double) = ch[c].fold(x / 255.0) { acc, t -> t.at(acc) } * 255.0
        val q = flatCurve(s.optJSONArray("ToneCurvePV2012$k"))
        val p0 = if (q.isEmpty()) doubleArrayOf(0.0, 0.0, 255.0, 255.0) else q
        val lo = p0[0]; val hi = p0[p0.size - 2]
        fun rnd(v: Double) = floor(v + 0.5)
        val xs = mutableListOf(lo, hi)
        while (xs.size < 16) {
            val pts = DoubleArray(xs.size * 2)
            for (i in xs.indices) { pts[2 * i] = xs[i]; pts[2 * i + 1] = rnd(f(xs[i])) }
            val tbl = CurveTable.cachedSpline(pts)
            var bestE = 0.0; var bestX = 0.0
            var x = lo
            while (x <= hi) {
                if (!xs.contains(x)) {
                    val d = abs(tbl.at(x / 255.0) * 255.0 - f(x))
                    if (d > bestE) { bestE = d; bestX = x }
                }
                x += 1.0
            }
            if (bestE < 0.6) break
            xs.add(bestX)
            xs.sort()
        }
        val outArr = JSONArray()
        for (x in xs) { outArr.put(x); outArr.put(rnd(f(x))) }
        r.put("ToneCurvePV2012$k", outArr)
    }
    return r
}
