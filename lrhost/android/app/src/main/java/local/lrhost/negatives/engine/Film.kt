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
        EXPOSURE(15), CONTRAST(18), HIGHLIGHTS(19), SHADOWS(20), BLACKS(21), WARMTH(22), TINT(23), LIGHT(24, 0.5),
        SHADOW_WARMTH(25), HIGHLIGHT_WARMTH(26), SATURATION(27), SKIES(28), STONE(29), LEAVES(30)
    }

    operator fun get(s: Slider): Double = v[s.at]
    fun value(i: Int): Double = v[i]
    val look: Look get() = Look.entries.getOrElse(v[13].toInt()) { Look.ACCURATE }
    val bw: Boolean get() = v[14] != 0.0

    /** What the film turned out to be. */
    val film: String get() = listOf("Colour film", "Kodak film", "Fujifilm (Japan)")[v[12].toInt().mod(3)]

    /** %.6g like the iPhone app writes it. */
    val text: String get() = v.joinToString(" ") { number(it) }

    private fun edit(f: (DoubleArray) -> Unit) = FilmPrint(v.copyOf().also(f))
    fun with(s: Slider, x: Double) = edit { it[s.at] = x }
    fun with(l: Look) = edit { it[13] = l.ordinal.toDouble() }
    fun withBw(on: Boolean) = edit { it[14] = if (on) 1.0 else 0.0 }

    /** Another photo's sliders and look on this photo's own film, light and range. */
    fun withLookOf(o: FilmPrint) = edit { n -> for (i in 13..15) n[i] = o.v[i]; for (i in 18..30) n[i] = o.v[i] }
    fun reset() = edit { n -> n[13] = 0.0; n[15] = 0.0; for (i in 18..30) n[i] = 0.0; n[Slider.LIGHT.at] = Slider.LIGHT.normal }

    /** The user tapped something grey; c: its camera colour. */
    fun withGrey(c: DoubleArray): FilmPrint {
        val d = FloatArray(3) { (-log10(max(c[it] / v[1 + it], 1e-4))).toFloat() }
        return NativeBridge.nativeFilmGrey(v, d)?.let(::FilmPrint) ?: this
    }

    /** Colour table for the renderers. n: steps, 33 while editing and 49 for files. */
    fun bake(n: Int): Pair<FloatArray, FloatArray>? {
        if (!NativeBridge.loaded) return null
        val gain = FloatArray(3)
        val lut = NativeBridge.nativeFilmBake(v, n, gain) ?: return null
        return Pair(gain, lut)
    }

    fun write(to: JSONObject) { to.put(KEY, "${mark(to)} $text") }

    companion object {
        const val KEY = "NegativesFilm"
        const val VALUES = 31

        /** Camera colour to density; the same for every photo. */
        val curve: CurveTable by lazy { CurveTable(NativeBridge.nativeFilmCurve()) }

        fun parse(text: String?): FilmPrint? {
            if (text.isNullOrEmpty()) return null
            val a = text.split(' ').filter { it.isNotEmpty() }.map { it.toDoubleOrNull() ?: return null }
            if (a.size != VALUES || a[0] != 1.0 || a.any { !it.isFinite() }) return null
            return FilmPrint(a.toDoubleArray())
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
        fun learn(scans: List<ByteArray>, cameras: List<Int>, known: List<FilmPrint> = emptyList()): List<FilmPrint> {
            val old = if (known.isEmpty()) null else DoubleArray(known.size * VALUES) { known[it / VALUES].v[it % VALUES] }
            val a = NativeBridge.nativeFilmLearn(scans.toTypedArray(), cameras.toIntArray(), old) ?: error("The film could not be measured")
            return scans.indices.map { FilmPrint(a.copyOfRange(it * VALUES, (it + 1) * VALUES)) }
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
