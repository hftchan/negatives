package local.lrhost.negatives.engine

import org.json.JSONObject
import kotlin.math.min

// Film looks: 3D colour tables stored in Lightroom XMP preset files (DNG 1.6 RGBTable, base-85 + zlib).
// Exact port of lrhost/native/engine/Look.swift.
private val B85_DIGITS: IntArray = IntArray(256).also { d ->
    val alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#"
    alphabet.forEachIndexed { i, c -> d[c.code] = i }
}

private fun unescapeXml(s: String): String {
    if (!s.contains('&')) return s
    val out = StringBuilder(s.length)
    var i = 0
    while (i < s.length) {
        val a = s.indexOf('&', i)
        if (a < 0) { out.append(s, i, s.length); break }
        out.append(s, i, a)
        val z = s.indexOf(';', a)
        if (z < 0) { out.append(s, a, s.length); break }
        val e = s.substring(a + 1, z)
        when {
            e == "amp" -> out.append('&')
            e == "lt" -> out.append('<')
            e == "gt" -> out.append('>')
            e == "quot" -> out.append('"')
            e == "apos" -> out.append('\'')
            e.startsWith("#x") -> e.drop(2).toIntOrNull(16)?.let { out.appendCodePoint(it) }
            e.startsWith("#") -> e.drop(1).toIntOrNull()?.let { out.appendCodePoint(it) }
        }
        i = z + 1
    }
    return out.toString()
}

class FilmLook private constructor(rawBytes: ByteArray?, table: FloatArray?, steps: Int) {
    constructor(rawBytes: ByteArray) : this(rawBytes, null, 0)
    /** A table made here (Film.kt): encoded in, encoded ProPhoto out. */
    constructor(table: FloatArray, steps: Int) : this(null, table, steps)

    val name: String
    val uuid: String?
    val key: String
    val text: String
    val n: Int
    val lut: FloatArray
    val prim: Int
    val gamma: Int
    val gamut: Int
    val params: JSONObject
    val supports: JSONObject
    val group: String

    init {
      if (table != null) {
        name = ""; uuid = null; key = ""; text = ""; n = steps; lut = table
        prim = 2; gamma = 1; gamut = 0; params = JSONObject(); supports = JSONObject(); group = ""
      } else {
        val x = String(rawBytes!!, Charsets.UTF_8)
        val a = HashMap<String, String>()
        val re = Regex("""crs:([A-Za-z0-9_]+)="([^"]*)"""")
        for (m in re.findAll(x)) {
            val k = m.groupValues[1]
            if (!a.containsKey(k)) a[k] = m.groupValues[2]
        }
        fun alt(k: String): String {
            val s = x.indexOf("<crs:$k>"); if (s < 0) return ""
            val t = x.indexOf("x-default\"", s); if (t < 0) return ""
            val g = x.indexOf('>', t); if (g < 0 || x[g - 1] == '/') return ""
            val end = x.indexOf('<', g + 1)
            return unescapeXml(if (end < 0) x.substring(g + 1) else x.substring(g + 1, end))
        }
        key = a["RGBTable"] ?: error("Look has no colour table")
        text = a["Table_$key"] ?: error("Look has no colour table")
        val s = unescapeXml(text).toByteArray(Charsets.UTF_8)
        val o = ByteArray(s.size * 4 / 5 + 8)
        var outLen = 0
        var i = 0
        while (i < s.size) {
            val cnt = min(5, s.size - i)
            var v = 0L; var f = 1L
            for (k in 0 until cnt) {
                v += B85_DIGITS[s[i + k].toInt() and 0xFF].toLong() * f
                f *= 85L
            }
            for (k in 0 until cnt - 1) {
                o[outLen++] = (v and 0xFF).toByte()
                v = v ushr 8
            }
            i += 5
        }
        if (outLen <= 4) error("The film look is damaged")
        val inflated = NativeBridge.nativeInflate(o.copyOfRange(4, outLen))
            ?: error("The film look is damaged")
        if (inflated.size <= 44) error("Unknown colour table layout")
        n = inflated.u32LE(12)
        if (inflated.u32LE(8) != 3 || n <= 1 || n >= 65 || inflated.size != 16 + 6 * n * n * n + 28) {
            error("Unknown colour table layout")
        }
        lut = FloatArray(3 * n * n * n)
        val nop = IntArray(n) { (it * 65535 + (n shr 1)) / (n - 1) }
        var p = 16; var w = 0
        for (ii in 0 until n) for (jj in 0 until n) for (kk in 0 until n) {
            for (c in intArrayOf(ii, jj, kk)) {
                lut[w++] = ((inflated.u16LE(p) + nop[c]) and 0xFFFF) / 65535f
                p += 2
            }
        }
        name = alt("Name")
        uuid = a["UUID"]
        prim = inflated.u32LE(p)
        gamma = inflated.u32LE(p + 4)
        gamut = inflated.u32LE(p + 8)
        group = alt("Group")
        params = JSONObject().apply {
            for (k in listOf("Version", "ProcessVersion", "ConvertToGrayscale", "CameraProfile", "CameraProfileDigest", "RGBTable")) {
                a[k]?.let { put(k, unescapeXml(it)) }
            }
        }
        supports = JSONObject().apply {
            for (k in listOf("SupportsAmount", "SupportsMonochrome", "SupportsOutputReferred")) {
                a[k]?.let { put(k, it.lowercase()) }
            }
        }
      }
    }
}
