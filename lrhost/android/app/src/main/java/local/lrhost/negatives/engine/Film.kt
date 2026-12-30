package local.lrhost.negatives.engine

import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale
import kotlin.math.log10
import kotlin.math.max

// Film Lab 2 on Android. Same numbers, storage and rules as native/engine/Film.swift; the colour itself is native/c/film.c.
// Why it works the way it does: lrhost/docs/COLOUR-RESEARCH.md

/** One photo's conversion: what was measured from its film, and the sliders. A row of numbers, the same on every device. */
class FilmPrint private constructor(private val v: DoubleArray, /** Curves, mixer, light and detail; stored apart, so older versions still open the photo. */ val tools: PrintTools = PrintTools()) {
    enum class Look(val title: String) { ACCURATE("Accurate"), KODAK("Kodak paper"), FUJI("Fuji paper") }

    /** Places in the row; see nf_save in film.c. All run from -1 to 1 except EXPOSURE (stops) and LIGHT (0 to 1). */
    enum class Slider(val at: Int, val normal: Double = 0.0) {
        EXPOSURE(15), CONTRAST(18), HIGHLIGHTS(19), SHADOWS(20), BLACKS(21), WARMTH(22), TINT(23), LIGHT(24, 0.75),
        SHADOW_WARMTH(25), HIGHLIGHT_WARMTH(26), SATURATION(27), SKIES(28), STONE(29), LEAVES(30),
        LOOK_LESS(31), WHITES(32), SHADOW_TINT(33), HIGHLIGHT_TINT(34), DETAIL(35), DUST(36), FRINGE(37), CHROMA(38), GRAIN(39)
    }

    operator fun get(s: Slider): Double = v[s.at]
    fun value(i: Int): Double = v[i]
    val look: Look get() = Look.entries.getOrElse(v[13].toInt()) { Look.ACCURATE }
    val bw: Boolean get() = v[14] != 0.0

    /** What the film turned out to be. */
    val film: String get() = listOf("Colour film", "Kodak film", "Fujifilm (Japan)")[maker]
    /** 0 not sure, 1 Kodak (also the Fujifilm made in the USA), 2 Fujifilm made in Japan */
    val maker: Int get() = v[12].toInt().mod(3)

    /** %.6g like the iPhone app writes it. Omit unused trailing sliders in both recipe versions. */
    private val numbers: String get() = v.take(if ((FIRST until VALUES).all { v[it] == 0.0 }) FIRST else if ((36 until VALUES).all { v[it] == 0.0 }) 36 else VALUES).joinToString(" ") { number(it) }
    /** The numbers, and after a bar the tools. */
    val text: String get() = tools.text.let { if (it.isEmpty()) numbers else "$numbers|$it" }

    private fun edit(f: (DoubleArray) -> Unit) = FilmPrint(v.copyOf().also(f), tools)
    /** Shadows, Whites and Blacks of 4.0 leave the darks and lights their steps. An edit that already used the older ones keeps its look. */
    fun with(s: Slider, x: Double) = edit { it[s.at] = x }.let { q ->
        if (s in TONE && !old && tools.tone < 2 && x != 0.0 && TONE.all { this[it] == 0.0 }) q.with(tools.copy(tone = 2)) else q
    }
    fun with(t: PrintTools) = FilmPrint(v, t)
    /** Uses the tone sliders from before 4.0, which cut off the darks and flattened the lights. */
    val oldTone: Boolean get() = !old && tools.tone < 2 && TONE.any { this[it] != 0.0 }
    fun with(l: Look) = edit { it[13] = l.ordinal.toDouble() }
    /** Warmth and tint mean toning in black and white, so they start afresh when the film type changes. */
    fun withBw(on: Boolean) = if (on == bw) this else edit { n -> for (i in listOf(22, 23, 25, 26, 33, 34)) n[i] = 0.0; n[14] = if (on) 1.0 else 0.0 }

    /** How much of the lens blur is taken out of full-size pictures, in percent; stored so that 0 means the usual 70. */
    val detail: Double get() = ((1 + v[35]) * USUAL_DETAIL).coerceIn(0.0, 100.0)
    fun withDetail(percent: Double) = with(Slider.DETAIL, percent / USUAL_DETAIL - 1)

    /** How many stops more light this scan could have had before the clear film would be too bright for the sensor. */
    val room: Double get() = max(0.0, -kotlin.math.log2(maxOf(v[1], v[2], v[3]) / 0.85))

    /** Ready-made style i of [styles]. */
    fun withStyle(i: Int): FilmPrint = NativeBridge.nativeFilmStyle(v, i)?.let { FilmPrint(it, if (old) tools else tools.copy(tone = 2)) } ?: this

    /** Printed like another photo. On the same film also with the same light and exposure (true), else only its look (false). */
    fun matching(o: FilmPrint): Pair<FilmPrint, Boolean> {
        val same = v[12] == o.v[12] && (4..9).all { v[it].toFloat() == o.v[it].toFloat() }
        return Pair(NativeBridge.nativeFilmMatch(v, o.v)?.let { FilmPrint(it, o.tools.copy(lights = tools.lights)) } ?: this, same)
    }

    /** The user's own styles are kept with the slider presets, so they reach every device the same way. */
    fun preset(name: String) = SliderPreset(name = name, entries = OWN.map { SliderPreset.Entry("film.$it", -1.0, 2.0, v[it]) })
    fun withStyle(s: SliderPreset) = edit { n ->
        for (i in OWN) n[i] = s.entries.firstOrNull { it.key == "film.$i" }?.value?.takeIf { it.isFinite() }?.coerceIn(if (i == 13 || i == 31) 0.0 else -1.0, if (i == 13) 2.0 else 1.0) ?: 0.0
        n[13] = Math.round(n[13]).toDouble()
    }

    /** Another photo's sliders and look on this photo's own film, light and range. */
    fun withLookOf(o: FilmPrint): FilmPrint {
        val src = if (o.old && !old) o.renewed() else o
        return (if (src.old) this else renewed()).edit { n -> for (i in 13..15) n[i] = src.v[i]; for (i in 18 until VALUES) n[i] = src.v[i] }.with(src.tools.copy(lights = tools.lights))
    }
    fun reset() = edit { n -> n[13] = 0.0; n[15] = 0.0; for (i in 18..35) n[i] = 0.0; n[Slider.LIGHT.at] = if (v[0] < 3) 0.5 else Slider.LIGHT.normal; if (!old && !bw) n[22] = 0.1 }.with(PrintTools())

    /** Made with an earlier version, so it keeps the colours it had. */
    val old: Boolean get() = v[0] < VERSION
    /** This version's colours, with the same sliders. */
    fun renewed(): FilmPrint = if (!old) this else NativeBridge.nativeFilmRenew(v)?.let { FilmPrint(it, tools) } ?: this

    /** The user tapped something grey; c: its camera colour. */
    fun withGrey(c: DoubleArray): FilmPrint {
        val d = FloatArray(3) { (-log10(max(c[it] / v[1 + it], 1e-4))).toFloat() }
        return NativeBridge.nativeFilmGrey(v, d)?.let { FilmPrint(it, tools) } ?: this
    }

    /** Colour table for the renderers. n: steps, 49 for colour Accurate, 33 for other previews and 97 for files. */
    fun bake(n: Int): Pair<FloatArray, FloatArray>? {
        if (!NativeBridge.loaded) return null
        val key = "$n $numbers|${tools.colourOnly.text}"
        synchronized(baked) { baked.firstOrNull { it.first == key }?.let { return it.second } }
        val gain = FloatArray(3)
        val lut = NativeBridge.nativeFilmBake(v, tools.text, n, gain) ?: return null
        val made = Pair(gain, lut)
        if (n < 97) synchronized(baked) { baked.addLast(Pair(key, made)); if (baked.size > 4) baked.removeFirst() }
        return made
    }

    /** What the light and detail tools need, measured on this picture; null without any. crop: 0..1. across: width of the full-size picture. */
    fun finish(im: Pic, crop: DoubleArray, across: Int): Finish? {
        if (!tools.spatial || !NativeBridge.loaded || im.ptr == 0L) return null
        val p = NativeBridge.nativeFinish(v, tools.text, im.ptr, im.w, im.h, FloatArray(4) { crop[it].toFloat() })
        return if (p == 0L) null else Finish(p, across)
    }
    /** For a finished file, which measures them itself. */
    val values: DoubleArray get() = v

    fun write(to: JSONObject) {
        to.put(KEY, "${mark(to)} $numbers")
        val t = tools.text
        // "" rather than nothing: the plug-in side only ever adds keys
        if (t.isNotEmpty() || to.has(PrintTools.KEY)) to.put(PrintTools.KEY, t)
    }

    companion object {
        const val KEY = "NegativesFilm"
        const val VALUES = 40
        /** NF_VERSION in film.h */
        const val VERSION = 4

        const val USUAL_DETAIL = 70.0
        private val TONE = listOf(Slider.SHADOWS, Slider.WHITES, Slider.BLACKS)
        /** The last few tables: moving a light or detail tool does not change the colours. */
        private val baked = ArrayDeque<Pair<String, Pair<FloatArray, FloatArray>>>()

        /** NR_FILM in native.h: from here on, full-size colour is made the way for scanned film. */
        private const val FILM_WAY = 2

        /** Same bit layout as native.h. Zoom and export render the same scan. */
        fun fileQuality(s: JSONObject, best: Boolean, clean: Boolean, period: Int = 6): Int {
            val f = of(s) ?: return if (best) 1 else 0
            var q = FILM_WAY + Math.round(f.detail).toInt()
            fun enabled(k: Slider) = if (f[k] == 0.0) clean && f.v[0] >= 2 && period == 6 else f[k] > 0
            if (enabled(Slider.DUST)) q += 4096 + if (f.bw) 2048 else 0
            if (enabled(Slider.FRINGE)) q += 8192
            if (!f.old) q += if (period == 2) 16384 else if (f.tools.real > 0) 0 else 512
            return q + 32768 * Math.round(f[Slider.CHROMA]*100).toInt() + 4194304 * Math.round(f[Slider.GRAIN]*100).toInt()
        }
        fun rawQuality(s: JSONObject, best: Boolean) = fileQuality(s, best, false)

        /** The first version had no more than this. */
        const val FIRST = 31
        private val OWN = listOf(13) + (18..23) + (25..34)

        /** Ready-made styles, for colour or black and white. */
        fun styles(bw: Boolean): List<String> = NativeBridge.nativeFilmStyles(bw)?.toList() ?: emptyList()

        /** Camera colour to density; the same for every photo. */
        val curve: CurveTable by lazy { CurveTable(NativeBridge.nativeFilmCurve()) }

        fun parse(whole: String?): FilmPrint? {
            if (whole.isNullOrEmpty()) return null
            val text = whole.substringBefore('|')
            val a = text.split(' ').filter { it.isNotEmpty() }.map { it.toDoubleOrNull() ?: return null }
            if ((a.size != VALUES && a.size != 36 && a.size != FIRST) || a[0] !in 1.0..VERSION.toDouble() || a[0] % 1.0 != 0.0 || a.any { !it.isFinite() || kotlin.math.abs(it) >= 1e6 }) return null
            // Match nf_load so corrupt synced prints fall back to the same curves on both platforms.
            if ((1..3).any { a[it].toFloat() <= 0f } ||
                a[12] !in 0.0..5.0 || a[12] % 1.0 != 0.0 ||
                a[13] !in 0.0..2.0 || a[13] % 1.0 != 0.0 ||
                (a[14] != 0.0 && a[14] != 1.0) || kotlin.math.abs(a[15]) >= 20.0 ||
                a[17] <= 0.1 || a[17] >= 10.0) return null
            if (a.size == VALUES && ((36..37).any { a[it] !in listOf(-1.0, 0.0, 1.0) } || (38..39).any { a[it] !in 0.0..1.0 })) return null
            return FilmPrint(a.toDoubleArray().copyOf(VALUES), PrintTools.parse(whole.substringAfter('|', "")))
        }

        /** The older curves stay underneath, for Lightroom and older versions. If anything else changes them, this no longer applies. */
        fun mark(s: JSONObject): Int {
            var sum = 0L; var i = 1L
            for (k in listOf("ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue")) {
                for (x in flatCurve(s.opt(k) as? JSONArray)) { sum = (sum + i * Math.round(x * 10)).mod(1_000_003L); i++ }
            }
            return sum.toInt()
        }

        fun of(s: JSONObject): FilmPrint? {
            val t = s.opt(KEY) as? String ?: return null
            val cut = t.indexOf(' ')
            if (cut <= 0 || t.substring(0, cut).toIntOrNull() != mark(s)) return null
            return parse(t.substring(cut + 1) + "|" + s.optString(PrintTools.KEY, ""))
        }

        /** One print of every film that was learned from a whole roll (eight photos or more), out of all the prints in the library. */
        fun films(prints: List<String>): List<FilmPrint> = prints.mapNotNull { parse(it) }.filter { !it.bw }
            .groupBy { it.v.slice(4..9) }.values.filter { it.size >= 8 }.map { it.first() }

        /** Learn the film from these scans, in the order they were taken, and make a print of each. known: films learned before, for when there are only a few photos now. */
        fun learn(scans: List<ByteArray>, cameras: List<Int>, known: List<FilmPrint> = emptyList(), times: List<Double> = emptyList()): List<FilmPrint> = learnRolls(scans, cameras, known, times).first

        /** The same, and which roll of film each photo is on: 0, 1, 2… times: when each was scanned, in seconds, 0 for not known: a pause while the next roll is loaded helps to tell rolls apart. */
        fun learnRolls(scans: List<ByteArray>, cameras: List<Int>, known: List<FilmPrint> = emptyList(), times: List<Double> = emptyList()): Pair<List<FilmPrint>, IntArray> {
            val old = if (known.isEmpty()) null else DoubleArray(known.size * VALUES) { known[it / VALUES].v[it % VALUES] }
            val rolls = IntArray(scans.size)
            val a = NativeBridge.nativeFilmLearn(scans.toTypedArray(), cameras.toIntArray(), old, rolls, times.takeIf { it.size == scans.size }?.toDoubleArray()) ?: error("The film could not be measured")
            return Pair(scans.indices.map { FilmPrint(a.copyOfRange(it * VALUES, (it + 1) * VALUES)) }, rolls)
        }

        /** C's %.6g: Java has no such format. */
        internal fun number(x: Double, digits: Int = 6): String {
            if (x == 0.0) return if (1 / x < 0) "-0" else "0"
            val e = String.format(Locale.ROOT, "%.${digits - 1}e", x)
            val exp = e.substringAfter('e').toInt()
            fun trim(s: String) = if (s.contains('.')) s.trimEnd('0').trimEnd('.') else s
            if (exp < -4 || exp >= digits) return trim(e.substringBefore('e')) + "e" + (if (exp < 0) "-" else "+") + Math.abs(exp).toString().padStart(2, '0')
            return trim(java.math.BigDecimal(x).setScale(digits - 1 - exp, java.math.RoundingMode.HALF_EVEN).toPlainString())
        }
    }
}

/** The tools of 4.0 as one photo has them. What they do is in native/c/tools.c; the text is what nf_tools reads, the same on every device. */
data class PrintTools(
    val tone: Int = 0,
    val curves: List<List<Point>> = List(4) { STRAIGHT },
    /** Per colour: hue, saturation, brightness. */
    val mix: List<List<Double>> = List(8) { listOf(0.0, 0.0, 0.0) },
    val vibrance: Double = 0.0, val vignette: Double = 0.0, val middle: Double = 0.5, val clarity: Double = 0.0, val mask: Double = 0.0,
    val sharp: Double = 0.0, val radius: Double = 3.0, val grain: Double = 0.0, val even: Double = 0.0,
    /** 1: grain is sharpened like the picture, as it is on the film (X-Trans). 0: as soft as the scanning lens left it. */
    val real: Double = 0.0,
    val lights: List<Light> = emptyList()
) {
    data class Point(val x: Double, val y: Double)
    enum class Kind(val number: Int, val title: String) { ELLIPSE(1, "Circle"), GRADIENT(2, "Gradient"), OUTSIDE(3, "Around") }
    /** A dodge or burn. Ellipse: middle and half width and height; gradient: from all to nothing; outside: everything but an ellipse. Places are parts of the uncropped picture. */
    data class Light(val kind: Kind = Kind.ELLIPSE, val x: Double = 0.5, val y: Double = 0.5, val x2: Double = 0.2, val y2: Double = 0.2, val feather: Double = 0.6, val exposure: Double = 0.0, val warmth: Double = 0.0, val tint: Double = 0.0)
    enum class Curve(val word: String, val title: String) { ALL("curve", "All"), RED("red", "Red"), GREEN("green", "Green"), BLUE("blue", "Blue") }

    val text: String get() {
        fun f(v: List<Double>) = v.joinToString(",") { short(it) }
        val t = StringBuilder()
        if (tone > 0) t.append(";tone=$tone")
        for (c in Curve.entries) if (curves[c.ordinal] != STRAIGHT) t.append(";${c.word}=" + curves[c.ordinal].joinToString(",") { String.format(Locale.ROOT, "%.4f,%.4f", it.x, it.y) })
        if (mix.any { m -> m.any { it != 0.0 } }) t.append(";mix=" + f(mix.flatten()))
        for ((name, value, normal) in listOf(Triple("vibrance", vibrance, 0.0), Triple("vignette", vignette, 0.0), Triple("middle", middle, 0.5), Triple("clarity", clarity, 0.0), Triple("mask", mask, 0.0),
            Triple("sharp", sharp, 0.0), Triple("radius", radius, 3.0), Triple("grain", grain, 0.0), Triple("even", even, 0.0), Triple("real", real, 0.0))) if (value != normal) t.append(";$name=${short(value)}")
        for (l in lights) t.append(";light=${l.kind.number}," + f(listOf(l.x, l.y, l.x2, l.y2, l.feather, l.exposure, l.warmth, l.tint)))
        return if (t.isEmpty()) "" else "1$t"
    }

    /** The curve as it is used, n heights from left to right. */
    fun line(c: Curve, n: Int): FloatArray? = if (NativeBridge.loaded) NativeBridge.nativeToolsCurve(text, c.ordinal, n) else null
    /** What the colour table depends on. */
    val colourOnly: PrintTools get() = PrintTools(tone = tone, curves = curves, mix = mix, vibrance = vibrance)
    /** Changes the light before the table. */
    val spatial: Boolean get() = vignette != 0.0 || clarity != 0.0 || mask != 0.0 || sharp != 0.0 || grain != 0.0 || even != 0.0 || lights.any { it.exposure != 0.0 || it.warmth != 0.0 || it.tint != 0.0 }

    fun with(c: Curve, points: List<Point>) = copy(curves = curves.mapIndexed { i, l -> if (i == c.ordinal) points else l })
    fun withMix(colour: Int, k: Int, x: Double) = copy(mix = mix.mapIndexed { i, l -> if (i == colour) l.mapIndexed { j, o -> if (j == k) x else o } else l })
    fun with(i: Int, l: Light) = copy(lights = lights.mapIndexed { j, o -> if (j == i) l else o })

    companion object {
        const val KEY = "NegativesPrint"
        val COLOURS = listOf("Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta")
        val STRAIGHT = listOf(Point(0.0, 0.0), Point(1.0, 1.0))
        /** NF_POINTS and NF_LIGHTS in film.h */
        const val MOST_POINTS = 16
        const val MOST_LIGHTS = 12

        /** C's %.4g */
        private fun short(x: Double): String = FilmPrint.number(x, 4)

        /** Unreadable, or a later format: no tools, as in nf_tools. */
        fun parse(text: String): PrintTools {
            if (text.isEmpty() || (NativeBridge.loaded && NativeBridge.nativeToolsCurve(text, 0, 0) == null)) return PrintTools()
            var t = PrintTools()
            for (part in text.split(';').drop(1)) {
                val k = part.substringBefore('=', ""); val v = part.substringAfter('=', "").split(',').map { it.trim().toDoubleOrNull() ?: return PrintTools() }
                val x = v[0]
                when (k) {
                    "tone" -> t = t.copy(tone = x.toInt())
                    "mix" -> if (v.size == 24) t = t.copy(mix = v.chunked(3))
                    "light" -> if (v.size == 9) Kind.entries.firstOrNull { it.number == x.toInt() }?.let { t = t.copy(lights = t.lights + Light(it, v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8])) }
                    "vibrance" -> t = t.copy(vibrance = x)
                    "vignette" -> t = t.copy(vignette = x)
                    "middle" -> t = t.copy(middle = x)
                    "clarity" -> t = t.copy(clarity = x)
                    "mask" -> t = t.copy(mask = x)
                    "sharp" -> t = t.copy(sharp = x)
                    "radius" -> t = t.copy(radius = x)
                    "grain" -> t = t.copy(grain = x)
                    "even" -> t = t.copy(even = x)
                    "real" -> t = t.copy(real = x)
                    else -> Curve.entries.firstOrNull { it.word == k }?.let { c -> if (v.size >= 4 && v.size % 2 == 0) t = t.with(c, v.chunked(2).map { Point(it[0], it[1]) }) }
                }
            }
            return t
        }
    }
}

/** The maps nf_finish made from one photo and its tools; freed with the object. across: width of the full-size picture, for the distances of sharpness and grain. */
class Finish(val ptr: Long, val across: Int) {
    /** light?, base?, grey (3), clarity, mask, middle, sharp, grain, even, radius */
    val info: FloatArray = NativeBridge.nativeFinishInfo(ptr) ?: FloatArray(12)
    @Suppress("deprecation")
    protected fun finalize() { NativeBridge.nativeFinishFree(ptr) }
}

/** How often each brightness occurs in the photo as it is printed. bins: 256 each for red, green, blue and brightness. low, high: the part of each colour without any detail left. */
class Histogram(v: FloatArray) {
    val bins: FloatArray = v.copyOf(1024)
    val low = v.copyOfRange(1024, 1027).max()
    val high = v.copyOfRange(1027, 1030).max()
    companion object {
        fun of(im: Pic, plan: DevelopPlan, b: DoubleArray): Histogram? {
            val finish = plan.finish
            val v = NativeBridge.nativeHistogram(im.ptr, im.w, im.h, FloatArray(4) { b[it].toFloat() }, ColorSpaceMode.SRGB.matrixFloat, ColorSpaceMode.SRGB.curve, finish?.ptr ?: 0L,
                plan.jniScalars, plan.jniInts, plan.curve?.data, plan.main?.data, plan.rgb[0].data, plan.rgb[1].data, plan.rgb[2].data, plan.hsv, plan.look?.lut)
            java.lang.ref.Reference.reachabilityFence(finish)
            return v?.let(::Histogram)
        }
    }
}

/** 1 for cameras with the sensor the colours were tuned on. */
val RawInfo.filmCamera: Int
    get() = if (model.uppercase(Locale.ROOT).replace("FUJIFILM ", "") in setOf("X-T4", "X-T3", "X-T30", "X-T30 II", "X-PRO3", "X100V", "X-S10", "X-E4")) 1 else 0

/** Dust and hairs the user pointed at. They belong to one photo and travel with its settings; the repair itself is nr_heal in optics.c. */
data class DustMarks(val list: List<Mark> = emptyList()) {
    /** A dot (both ends the same) or a hair, in parts of the picture's width and height as it lies on the sensor. r: part of the width. */
    data class Mark(val x: Double, val y: Double, val x2: Double, val y2: Double, val r: Double)

    /** As nr_raw_marks wants it; "" without any. */
    val text: String get() = if (list.isEmpty()) "" else "1" + list.joinToString("") { String.format(java.util.Locale.US, " %.5f %.5f %.5f %.5f %.6f", it.x, it.y, it.x2, it.y2, it.r) }

    /** "" rather than nothing: the plug-in side only ever adds keys. */
    fun write(to: JSONObject) { if (list.isNotEmpty() || to.has(KEY)) to.put(KEY, text) }

    /** The mark under a point, the newest first. tall: the picture's height over its width. */
    fun hit(x: Double, y: Double, tall: Double): Int = list.indexOfLast { m ->
        val dx = m.x2 - m.x; val dy = (m.y2 - m.y) * tall; val px = x - m.x; val py = (y - m.y) * tall; val l = dx * dx + dy * dy
        val t = if (l > 0) ((px * dx + py * dy) / l).coerceIn(0.0, 1.0) else 0.0
        kotlin.math.hypot(px - t * dx, py - t * dy) <= m.r
    }

    companion object {
        const val KEY = "NegativesDust"
        /** NR_MARKS in native.h */
        const val MOST = 200
        /** The largest radius, as a part of the picture's width. */
        const val WIDEST = 0.025

        fun text(s: JSONObject): String = s.optString(KEY, "")
        fun of(s: JSONObject): DustMarks {
            val v = text(s).split(' ').filter { it.isNotEmpty() }.map { it.toDoubleOrNull() ?: Double.NaN }
            if (v.firstOrNull() != 1.0) return DustMarks()
            return DustMarks((1..v.size - 5 step 5).map { v.subList(it, it + 5) }
                .filter { m -> m.all { it in 0.0..1.0 } && m[4] > 0 }.take(MOST).map { Mark(it[0], it[1], it[2], it[3], it[4]) })
        }
    }
}
