package local.lrhost.negatives.engine

import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale
import kotlin.math.log10
import kotlin.math.max

// Film Lab 2 on Android. Same numbers, storage and rules as native/engine/Film.swift; the colour itself is native/c/film.c.
// Why it works the way it does: lrhost/docs/COLOUR-RESEARCH.md

/** One photo's conversion: what was measured from its film, and the sliders. A row of numbers, the same on every device. */
class FilmPrint private constructor(private val v: DoubleArray) {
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
    val text: String get() = v.take(if ((FIRST until VALUES).all { v[it] == 0.0 }) FIRST else if ((36 until VALUES).all { v[it] == 0.0 }) 36 else VALUES).joinToString(" ") { number(it) }

    private fun edit(f: (DoubleArray) -> Unit) = FilmPrint(v.copyOf().also(f))
    fun with(s: Slider, x: Double) = edit { it[s.at] = x }
    fun with(l: Look) = edit { it[13] = l.ordinal.toDouble() }
    /** Warmth and tint mean toning in black and white, so they start afresh when the film type changes. */
    fun withBw(on: Boolean) = if (on == bw) this else edit { n -> for (i in listOf(22, 23, 25, 26, 33, 34)) n[i] = 0.0; n[14] = if (on) 1.0 else 0.0 }

    /** How much of the lens blur is taken out of full-size pictures, in percent; stored so that 0 means the usual 70. */
    val detail: Double get() = ((1 + v[35]) * USUAL_DETAIL).coerceIn(0.0, 100.0)
    fun withDetail(percent: Double) = with(Slider.DETAIL, percent / USUAL_DETAIL - 1)

    /** How many stops more light this scan could have had before the clear film would be too bright for the sensor. */
    val room: Double get() = max(0.0, -kotlin.math.log2(maxOf(v[1], v[2], v[3]) / 0.85))

    /** Ready-made style i of [styles]. */
    fun withStyle(i: Int): FilmPrint = NativeBridge.nativeFilmStyle(v, i)?.let(::FilmPrint) ?: this

    /** Printed like another photo. On the same film also with the same light and exposure (true), else only its look (false). */
    fun matching(o: FilmPrint): Pair<FilmPrint, Boolean> {
        val same = v[12] == o.v[12] && (4..9).all { v[it].toFloat() == o.v[it].toFloat() }
        return Pair(NativeBridge.nativeFilmMatch(v, o.v)?.let(::FilmPrint) ?: this, same)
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
        return (if (src.old) this else renewed()).edit { n -> for (i in 13..15) n[i] = src.v[i]; for (i in 18 until VALUES) n[i] = src.v[i] }
    }
    fun reset() = edit { n -> n[13] = 0.0; n[15] = 0.0; for (i in 18..35) n[i] = 0.0; n[Slider.LIGHT.at] = if (v[0] < 3) 0.5 else Slider.LIGHT.normal; if (!old && !bw) n[22] = 0.1 }

    /** Made with an earlier version, so it keeps the colours it had. */
    val old: Boolean get() = v[0] < VERSION
    /** This version's colours, with the same sliders. */
    fun renewed(): FilmPrint = if (!old) this else NativeBridge.nativeFilmRenew(v)?.let(::FilmPrint) ?: this

    /** The user tapped something grey; c: its camera colour. */
    fun withGrey(c: DoubleArray): FilmPrint {
        val d = FloatArray(3) { (-log10(max(c[it] / v[1 + it], 1e-4))).toFloat() }
        return NativeBridge.nativeFilmGrey(v, d)?.let(::FilmPrint) ?: this
    }

    /** Colour table for the renderers. n: steps, 49 for colour Accurate, 33 for other previews and 97 for files. */
    fun bake(n: Int): Pair<FloatArray, FloatArray>? {
        if (!NativeBridge.loaded) return null
        val gain = FloatArray(3)
        val lut = NativeBridge.nativeFilmBake(v, n, gain) ?: return null
        return Pair(gain, lut)
    }

    fun write(to: JSONObject) { to.put(KEY, "${mark(to)} $text") }

    companion object {
        const val KEY = "NegativesFilm"
        const val VALUES = 40
        /** NF_VERSION in film.h */
        const val VERSION = 4

        const val USUAL_DETAIL = 70.0

        /** NR_FILM in native.h: from here on, full-size colour is made the way for scanned film. */
        private const val FILM_WAY = 2

        /** Same bit layout as native.h. Zoom and export render the same scan. */
        fun fileQuality(s: JSONObject, best: Boolean, clean: Boolean, period: Int = 6): Int {
            val f = of(s) ?: return if (best) 1 else 0
            var q = FILM_WAY + Math.round(f.detail).toInt()
            fun enabled(k: Slider) = if (f[k] == 0.0) clean && f.v[0] >= 2 && period == 6 else f[k] > 0
            if (enabled(Slider.DUST)) q += 4096 + if (f.bw) 2048 else 0
            if (enabled(Slider.FRINGE)) q += 8192
            if (!f.old) q += if (period == 2) 16384 else 512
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

        fun parse(text: String?): FilmPrint? {
            if (text.isNullOrEmpty()) return null
            val a = text.split(' ').filter { it.isNotEmpty() }.map { it.toDoubleOrNull() ?: return null }
            if ((a.size != VALUES && a.size != 36 && a.size != FIRST) || a[0] !in 1.0..VERSION.toDouble() || a[0] % 1.0 != 0.0 || a.any { !it.isFinite() || kotlin.math.abs(it) >= 1e6 }) return null
            // Match nf_load so corrupt synced prints fall back to the same curves on both platforms.
            if ((1..3).any { a[it].toFloat() <= 0f } ||
                a[12] !in 0.0..5.0 || a[12] % 1.0 != 0.0 ||
                a[13] !in 0.0..2.0 || a[13] % 1.0 != 0.0 ||
                (a[14] != 0.0 && a[14] != 1.0) || kotlin.math.abs(a[15]) >= 20.0 ||
                a[17] <= 0.1 || a[17] >= 10.0) return null
            if (a.size == VALUES && ((36..37).any { a[it] !in listOf(-1.0, 0.0, 1.0) } || (38..39).any { a[it] !in 0.0..1.0 })) return null
            return FilmPrint(a.toDoubleArray().copyOf(VALUES))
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
            return parse(t.substring(cut + 1))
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
        internal fun number(x: Double): String {
            if (x == 0.0) return if (1 / x < 0) "-0" else "0"
            val e = String.format(Locale.ROOT, "%.5e", x)
            val exp = e.substringAfter('e').toInt()
            fun trim(s: String) = if (s.contains('.')) s.trimEnd('0').trimEnd('.') else s
            if (exp < -4 || exp >= 6) return trim(e.substringBefore('e')) + "e" + (if (exp < 0) "-" else "+") + Math.abs(exp).toString().padStart(2, '0')
            return trim(java.math.BigDecimal(x).setScale(5 - exp, java.math.RoundingMode.HALF_EVEN).toPlainString())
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
