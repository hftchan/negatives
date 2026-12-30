package local.lrhost.negatives.engine

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import kotlin.math.*

data class Framing(val angle: Double = 0.0, val stretch: Double = 0.0) {
    data class Map(val a: Double, val b: Double, val c: Double, val d: Double) {
        fun sample(u: Double, v: Double): Pair<Double, Double> =
            Pair(0.5 + a * (u - 0.5) + b * (v - 0.5), 0.5 + c * (u - 0.5) + d * (v - 0.5))
    }

    val isIdentity: Boolean get() = angle == 0.0 && stretch == 0.0

    fun mapping(aspect: Double): Map {
        val r = angle.coerceIn(-15.0, 15.0) * PI / 180.0
        val k = 1.0 + stretch.coerceIn(-30.0, 30.0) / 100.0
        val ratio = if (aspect.isFinite() && aspect > 0) aspect else 1.0
        val a = cos(r) / k
        val b = sin(r) / ratio
        val c = -sin(r) * ratio / k
        val d = cos(r)
        val scale = max(abs(a) + abs(b), abs(c) + abs(d))
        return Map(a / scale, b / scale, c / scale, d / scale)
    }

    fun toJson(): JSONObject = JSONObject().put("angle", angle).put("stretch", stretch)

    companion object {
        fun fromJson(j: JSONObject?): Framing = if (j == null) Framing()
        else Framing(j.optDouble("angle", 0.0), j.optDouble("stretch", 0.0))
    }
}

data class EditVersion(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val snap: String,
    val settings: String,
    val rotation: Int,
    val framing: Framing,
    val filmLab: FilmLab.Recipe? = null
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("name", name)
        put("snap", snap)
        put("settings", settings)
        put("rotation", rotation)
        put("framing", framing.toJson())
        if (filmLab != null) put("filmLab", filmLab.toJson())
    }

    companion object {
        fun fromJson(j: JSONObject): EditVersion = EditVersion(
            id = j.optString("id", UUID.randomUUID().toString()),
            name = j.optString("name", "Version"),
            snap = j.optString("snap", ""),
            settings = j.optString("settings", "{}"),
            rotation = j.optInt("rotation", 0),
            framing = Framing.fromJson(j.optJSONObject("framing")),
            filmLab = j.optJSONObject("filmLab")?.let { FilmLab.Recipe.fromJson(it) }
        )

        fun listFromJsonString(raw: String?): List<EditVersion> {
            if (raw.isNullOrBlank()) return emptyList()
            return try {
                val arr = JSONArray(raw)
                (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.let(::fromJson) }
            } catch (_: Throwable) { emptyList() }
        }

        fun listToJsonString(list: List<EditVersion>): String =
            JSONArray().apply { list.forEach { put(it.toJson()) } }.toString()
    }
}

data class SliderPreset(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val entries: List<Entry>
) {
    data class Entry(val key: String, val low: Double, val high: Double, val value: Double) {
        fun matches(other: Entry): Boolean =
            key == other.key && low == other.low && high == other.high && value in low..high

        fun toJson(): JSONObject = JSONObject().put("key", key).put("low", low).put("high", high).put("value", value)
        companion object {
            fun fromJson(j: JSONObject) = Entry(j.optString("key"), j.optDouble("low"), j.optDouble("high"), j.optDouble("value"))
        }
    }

    /** A style of Film Lab 2, not sliders of a plug-in. */
    val isFilmStyle: Boolean get() = entries.isNotEmpty() && entries.all { it.key.startsWith("film.") }

    fun toJson(): JSONObject = JSONObject().put("id", id).put("name", name)
        .put("entries", JSONArray().apply { entries.forEach { put(it.toJson()) } })

    companion object {
        fun fromJson(j: JSONObject): SliderPreset {
            val arr = j.optJSONArray("entries") ?: JSONArray()
            val list = (0 until arr.length()).mapNotNull { arr.optJSONObject(it)?.let(Entry::fromJson) }
            return SliderPreset(j.optString("id", UUID.randomUUID().toString()), j.optString("name", "Preset"), list)
        }
    }
}

enum class CropGrid(val label: String) {
    OFF("Off"),
    THIRDS("Thirds"),
    FINE("Fine"),
    GOLDEN("Golden ratio"),
    CENTER("Crosshair");

    val lines: FloatArray
        get() = when (this) {
            OFF -> FloatArray(0)
            THIRDS -> floatArrayOf(1f / 3f, 2f / 3f)
            FINE -> FloatArray(7) { (it + 1) / 8f }
            GOLDEN -> floatArrayOf(0.381966f, 0.618034f)
            CENTER -> floatArrayOf(0.5f)
        }

    companion object {
        fun fromLabel(s: String?): CropGrid = entries.firstOrNull { it.label == s } ?: THIRDS
    }
}

enum class CropRatio(val label: String, val value: Double?) {
    FREE("Free", null),
    FILM("3:2", 1.5),
    SQUARE("1:1", 1.0),
    SIX7("7:6", 7.0 / 6.0),
    SIX45("4:3", 4.0 / 3.0),
    FOUR5("5:4", 1.25),
    WIDE("16:9", 16.0 / 9.0),
    PANORAMA("2:1", 2.0),
    CINEMA("65:24", 65.0 / 24.0),
    PAPER("7:5", 1.4);

    fun fit(l: Double, t: Double, r: Double, b: Double, wPx: Int, hPx: Int, rot: Int, portrait: Boolean): DoubleArray {
        var v = value ?: return doubleArrayOf(l, t, r, b)
        if (wPx <= 0 || hPx <= 0) return doubleArrayOf(l, t, r, b)
        val W = (r - l) * wPx; val H = (b - t) * hPx
        if (portrait != ((rot and 1) == 1)) v = 1.0 / v
        val nw = min(W, H * v); val nh = nw / v
        val cx = (l + r) / 2.0; val cy = (t + b) / 2.0
        val fw = nw / wPx; val fh = nh / hPx
        return doubleArrayOf(cx - fw / 2, cy - fh / 2, cx + fw / 2, cy + fh / 2)
    }
}

enum class ExportFormat(
    val id: String,
    val ext: String,
    val mime: String,
    val about: String,
    val depths: List<Int>,
    val lossy: Boolean,
    val androidExclusive: Boolean = false
) {
    ULTRA_HDR("Ultra HDR", "jpg", "image/jpeg", "Android HDR Gain Map JPEG — film highlights glow on Pixel OLED & Google Photos, backward-compatible everywhere.", listOf(8), true, true),
    JPEG("JPEG", "jpg", "image/jpeg", "Opens everywhere. Best for standard sharing.", listOf(8), true),
    WEBP("WebP", "webp", "image/webp", "Modern Google format: tiny files or lossless.", listOf(8), true),
    PNG("PNG", "png", "image/png", "Lossless. Great for archival web & graphics.", listOf(8), false),
    TIFF("TIFF", "tif", "image/tiff", "Lossless 16-bit via libtiff, for editing and printing.", listOf(8, 16), false),
    JXL("JPEG XL", "jxl", "image/jxl", "Newest format: smallest 16-bit files, or lossless.", listOf(8, 16), true),
    DNG("DNG", "dng", "image/x-adobe-dng", "The untouched raw plus your edit, for Lightroom.", listOf(16), false);

    companion object {
        fun fromId(s: String?): ExportFormat = entries.firstOrNull { it.id == s || it.name == s } ?: ULTRA_HDR
    }
}

data class ExportOptions(
    val format: ExportFormat = ExportFormat.ULTRA_HDR,
    val quality: Double = 0.92,
    val lossless: Boolean = false,
    val depth: Map<String, Int> = emptyMap(),
    val space: ColorSpaceMode = ColorSpaceMode.P3,
    val longEdge: Int = 0,
    val sharpen: Double = 0.0,
    val facts: Boolean = true,
    val compress: Boolean = true,
    val mask: Boolean = false,
    val naming: Int = 0,
    val clean: Boolean = true
) {
    val bits: Int get() = depth[format.id]?.takeIf { it in format.depths } ?: format.depths.last()

    fun targetSize(w: Int, h: Int): Pair<Int, Int> {
        val m = max(w, h)
        if (format == ExportFormat.DNG || longEdge <= 0 || m <= longEdge || m == 0) return Pair(w, h)
        val f = longEdge.toDouble() / m.toDouble()
        return Pair(max(1, (w * f).roundToInt()), max(1, (h * f).roundToInt()))
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("format", format.id)
        put("quality", quality)
        put("lossless", lossless)
        put("depth", JSONObject(depth))
        put("space", space.id)
        put("long", longEdge)
        put("sharpen", sharpen)
        put("facts", facts)
        put("compress", compress)
        put("mask", mask)
        put("naming", naming)
        put("clean", clean)
    }

    companion object {
        fun fromJson(j: JSONObject?): ExportOptions {
            if (j == null) return ExportOptions()
            val dMap = HashMap<String, Int>()
            j.optJSONObject("depth")?.let { d ->
                d.keys().forEach { k -> dMap[k] = d.optInt(k, 8) }
            }
            return ExportOptions(
                format = ExportFormat.fromId(j.optString("format", ExportFormat.ULTRA_HDR.id)),
                quality = j.optDouble("quality", 0.92).takeIf { it.isFinite() }?.coerceIn(0.3, 1.0) ?: 0.92,
                lossless = j.optBoolean("lossless", false),
                depth = dMap,
                space = ColorSpaceMode.fromId(j.optString("space", ColorSpaceMode.P3.id)),
                longEdge = j.optInt("long", 0).coerceAtLeast(0),
                sharpen = j.optDouble("sharpen", 0.0).takeIf { it.isFinite() }?.coerceIn(0.0, 1.0) ?: 0.0,
                facts = j.optBoolean("facts", true),
                compress = j.optBoolean("compress", true),
                mask = j.optBoolean("mask", false),
                naming = j.optInt("naming", 0),
                clean = j.optBoolean("clean", true)
            )
        }
    }
}
