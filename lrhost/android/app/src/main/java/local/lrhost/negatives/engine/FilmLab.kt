package local.lrhost.negatives.engine

import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.*

// Clean-room photographic negative development engine (Beer-Lambert optical density + RA-4 print sensitometry).
// 100% mathematical & JSON parity with lrhost/native/engine/FilmLab.swift so recipes sync seamlessly across iOS & Android!

enum class ConversionEngine(val label: String) {
    BUILTIN("Built-in Film Lab"),
    PLUGIN("Negative Lab Pro");

    companion object {
        fun fromLabel(s: String?): ConversionEngine = entries.firstOrNull { it.label == s } ?: BUILTIN
    }
}

object FilmLab {
    enum class FilmType(val label: String) {
        COLOR("Color (C-41)"),
        BW("Black & White");

        companion object {
            fun fromLabel(s: String?): FilmType = entries.firstOrNull { it.label == s } ?: COLOR
        }
    }

    enum class ToneProfile(val label: String) {
        STANDARD("Standard"),
        CINEMATIC("Cinematic"),
        PUNCHY("Punchy"),
        WARM("Warm Lab"),
        COOL("Cool Lab"),
        LINEAR("Linear");

        companion object {
            fun fromLabel(s: String?): ToneProfile = entries.firstOrNull { it.label == s } ?: STANDARD
        }
    }

    data class Analysis(val density: List<List<Double>>) {
        val densitySpan: Double
            get() {
                if (density.size != 3) return 0.0
                return (0..2).sumOf { max(0.05, density(it, 0.004) - density(it, 0.996)) } / 3.0
            }
        val estimatedStops: Double get() = densitySpan / 0.186

        fun density(channel: Int, q: Double): Double {
            val vals = density[channel]
            if (vals.size != QUANTILES.size) return 0.5
            val qq = q.coerceIn(QUANTILES.first(), QUANTILES.last())
            if (qq <= QUANTILES[0]) return vals[0]
            if (qq >= QUANTILES.last()) return vals.last()
            var hi = 1
            while (hi < QUANTILES.size - 1 && QUANTILES[hi] < qq) hi++
            val lo = hi - 1
            val t = (qq - QUANTILES[lo]) / max(1e-9, QUANTILES[hi] - QUANTILES[lo])
            return vals[lo] + (vals[hi] - vals[lo]) * t
        }

        fun toJson(): JSONObject = JSONObject().put(
            "density",
            JSONArray().apply { density.forEach { ch -> put(JSONArray().apply { ch.forEach { put(it) } }) } }
        )

        companion object {
            val QUANTILES = doubleArrayOf(
                0.0005, 0.001, 0.002, 0.004, 0.007, 0.01, 0.02, 0.05,
                0.10, 0.20, 0.35, 0.50, 0.65, 0.80, 0.90, 0.95,
                0.98, 0.99, 0.993, 0.996, 0.998, 0.999, 0.9995
            )

            fun fromJson(j: JSONObject?): Analysis? {
                val arr = j?.optJSONArray("density") ?: return null
                if (arr.length() != 3) return null
                val out = (0..2).map { c ->
                    val ca = arr.optJSONArray(c) ?: return null
                    (0 until ca.length()).map { ca.optDouble(it, 0.5) }
                }
                return Analysis(out)
            }
        }
    }

    data class Recipe(
        val filmType: FilmType = FilmType.COLOR,
        val toneProfile: ToneProfile = ToneProfile.STANDARD,
        val borderBuffer: Double = 6.0,
        val autoColor: Double = 78.0,
        val whiteClip: Double = 0.0,
        val blackClip: Double = 0.0,
        val brightness: Double = 0.0,
        val contrast: Double = 0.0,
        val highlights: Double = 0.0,
        val shadows: Double = 0.0,
        val whites: Double = 0.0,
        val blacks: Double = 0.0,
        val warmth: Double = 0.0,
        val tint: Double = 0.0,
        val shadowWarmth: Double = 0.0,
        val shadowTint: Double = 0.0,
        val midWarmth: Double = 0.0,
        val midTint: Double = 0.0,
        val highWarmth: Double = 0.0,
        val highTint: Double = 0.0,
        val saturation: Double = 8.0,
        val analysis: Analysis? = null,
        /** Film Lab 2 (Film.kt). null: this photo uses the older conversion above. */
        val print: String? = null
    ) {
        /** Another photo's look on this photo's own measurements. */
        fun withLookFrom(other: Recipe): Recipe {
            val mine = FilmPrint.parse(print)
            val theirs = FilmPrint.parse(other.print)
            return other.copy(analysis = this.analysis, print = if (theirs == null) null else mine?.withLookOf(theirs)?.text)
        }

        fun toJson(): JSONObject = JSONObject().apply {
            put("filmType", filmType.label)
            put("toneProfile", toneProfile.label)
            put("borderBuffer", borderBuffer)
            put("autoColor", autoColor)
            put("whiteClip", whiteClip)
            put("blackClip", blackClip)
            put("brightness", brightness)
            put("contrast", contrast)
            put("highlights", highlights)
            put("shadows", shadows)
            put("whites", whites)
            put("blacks", blacks)
            put("warmth", warmth)
            put("tint", tint)
            put("shadowWarmth", shadowWarmth)
            put("shadowTint", shadowTint)
            put("midWarmth", midWarmth)
            put("midTint", midTint)
            put("highWarmth", highWarmth)
            put("highTint", highTint)
            put("saturation", saturation)
            if (analysis != null) put("analysis", analysis.toJson())
            if (print != null) put("print", print)
        }

        companion object {
            fun fromJson(j: JSONObject?): Recipe? {
                if (j == null) return null
                return Recipe(
                    filmType = FilmType.fromLabel(j.optString("filmType", FilmType.COLOR.label)),
                    toneProfile = ToneProfile.fromLabel(j.optString("toneProfile", ToneProfile.STANDARD.label)),
                    borderBuffer = j.optDouble("borderBuffer", 6.0),
                    autoColor = j.optDouble("autoColor", 78.0),
                    whiteClip = j.optDouble("whiteClip", 0.0),
                    blackClip = j.optDouble("blackClip", 0.0),
                    brightness = j.optDouble("brightness", 0.0),
                    contrast = j.optDouble("contrast", 0.0),
                    highlights = j.optDouble("highlights", 0.0),
                    shadows = j.optDouble("shadows", 0.0),
                    whites = j.optDouble("whites", 0.0),
                    blacks = j.optDouble("blacks", 0.0),
                    warmth = j.optDouble("warmth", 0.0),
                    tint = j.optDouble("tint", 0.0),
                    shadowWarmth = j.optDouble("shadowWarmth", 0.0),
                    shadowTint = j.optDouble("shadowTint", 0.0),
                    midWarmth = j.optDouble("midWarmth", 0.0),
                    midTint = j.optDouble("midTint", 0.0),
                    highWarmth = j.optDouble("highWarmth", 0.0),
                    highTint = j.optDouble("highTint", 0.0),
                    saturation = j.optDouble("saturation", 8.0),
                    analysis = Analysis.fromJson(j.optJSONObject("analysis")),
                    print = (j.opt("print") as? String)?.takeIf { it.isNotEmpty() }
                )
            }
        }
    }

    fun srgbToLinear(x: Double): Double {
        val v = x.coerceIn(0.0, 1.0)
        return if (v <= 0.04045) v / 12.92 else ((v + 0.055) / 1.055).pow(2.4)
    }

    fun linearToSRGB(x: Double): Double {
        val v = x.coerceIn(0.0, 1.0)
        return if (v <= 0.0031308) 12.92 * v else 1.055 * v.pow(1.0 / 2.4) - 0.055
    }

    fun analyze(pic: Pic, profile: CameraProfile, neutral: DoubleArray, settings: JSONObject, borderBuffer: Double = 6.0): Analysis {
        val b = cropBox(settings)
        val inset = (borderBuffer / 100.0).coerceIn(0.0, 0.30)
        val cwFrac = b[2] - b[0]; val chFrac = b[3] - b[1]
        val x0f = b[0] + cwFrac * inset; val x1f = b[2] - cwFrac * inset
        val y0f = b[1] + chFrac * inset; val y1f = b[3] - chFrac * inset
        val x0 = (x0f * pic.w).toInt().coerceIn(0, pic.w - 1)
        val y0 = (y0f * pic.h).toInt().coerceIn(0, pic.h - 1)
        val cw = max(1, min(pic.w - x0, ((x1f - x0f) * pic.w).toInt()))
        val ch = max(1, min(pic.h - y0, ((y1f - y0f) * pic.h).toInt()))
        val scale = min(1.0, 320.0 / max(cw, ch))
        val outW = max(1, (cw * scale).roundToInt())
        val outH = max(1, (ch * scale).roundToInt())

        val baseSettings = JSONObject().apply {
            for (k in listOf("WhiteBalance", "Temperature", "Tint", "Exposure2012")) {
                if (settings.has(k)) put(k, settings.opt(k))
            }
            val idCurve = JSONArray().put(0).put(0).put(255).put(255)
            put("ToneCurvePV2012", idCurve)
            put("ToneCurvePV2012Red", idCurve)
            put("ToneCurvePV2012Green", idCurve)
            put("ToneCurvePV2012Blue", idCurve)
        }
        val basePlan = DevelopPlan(profile, neutral, baseSettings, null)
        val flat = NativeBridge.nativeAnalyzeFilmLab(
            pic.ptr, pic.w, pic.h, x0, y0, cw, ch, outW, outH,
            basePlan.jniScalars, basePlan.jniInts,
            basePlan.curve?.data, basePlan.main?.data,
            basePlan.rgb[0].data, basePlan.rgb[1].data, basePlan.rgb[2].data,
            basePlan.hsv, null, Analysis.QUANTILES
        ) ?: error("Negative density analysis failed")

        val qn = Analysis.QUANTILES.size
        return Analysis((0..2).map { c -> (0 until qn).map { flat[c * qn + it] } })
    }

    private fun sCurve(y: Double, strength: Double): Double {
        val v = y.coerceIn(0.0, 1.0)
        if (abs(strength) < 1e-6) return v
        val k = strength.coerceIn(-0.26, 0.26)
        return (v - k * sin(2.0 * PI * v) / (2.0 * PI)).coerceIn(0.0, 1.0)
    }

    fun developSettings(recipe: Recipe): JSONObject {
        val analysis = recipe.analysis ?: return JSONObject()
        if (analysis.density.size != 3) return JSONObject()

        val wq = (0.0035 * 2.0.pow(recipe.whiteClip / 16.0)).coerceIn(0.0005, 0.05)
        val bq = (1.0 - 0.0045 * 2.0.pow(recipe.blackClip / 16.0)).coerceIn(0.95, 0.9995)

        val dBlack = DoubleArray(3)
        val dWhite = DoubleArray(3)
        val dMid = DoubleArray(3)
        for (c in 0..2) {
            val lowD = analysis.density(c, bq)
            val highD = analysis.density(c, wq)
            val span = max(0.10, highD - lowD)
            val blackPad = if (recipe.blackClip < 0) (-recipe.blackClip / 50.0) * 0.14 * span else 0.0
            val whitePad = if (recipe.whiteClip < 0) (-recipe.whiteClip / 50.0) * 0.14 * span else 0.0
            dBlack[c] = lowD - blackPad
            dWhite[c] = highD + whitePad
            dMid[c] = analysis.density(c, 0.50)
        }

        if (recipe.filmType == FilmType.BW) {
            val bAvg = 0.25 * dBlack[0] + 0.60 * dBlack[1] + 0.15 * dBlack[2]
            val wAvg = 0.25 * dWhite[0] + 0.60 * dWhite[1] + 0.15 * dWhite[2]
            val mAvg = 0.25 * dMid[0] + 0.60 * dMid[1] + 0.15 * dMid[2]
            for (c in 0..2) { dBlack[c] = bAvg; dWhite[c] = wAvg; dMid[c] = mAvg }
        }

        val mNorm = DoubleArray(3) { c -> ((dMid[c] - dBlack[c]) / max(0.10, dWhite[c] - dBlack[c])).coerceIn(0.14, 0.86) }
        val mAvg = (mNorm[0] + mNorm[1] + mNorm[2]) / 3.0
        val targetBaseMid = mAvg * 0.65 + 0.47 * 0.35
        val autoFrac = (recipe.autoColor / 100.0).coerceIn(0.0, 1.0)
        val layerGamma = DoubleArray(3) { c ->
            val t = mNorm[c] + autoFrac * (targetBaseMid - mNorm[c])
            (ln(t.coerceIn(0.12, 0.88)) / ln(mNorm[c])).coerceIn(0.60, 1.65)
        }

        val profilePaperK: Double; val profileSCurve: Double; val profileToeLift: Double; val profileShoulder: Double; val profileRGBShift: DoubleArray
        when (recipe.toneProfile) {
            ToneProfile.STANDARD -> { profilePaperK = 1.32; profileSCurve = 0.10; profileToeLift = 0.008; profileShoulder = 0.06; profileRGBShift = doubleArrayOf(0.0, 0.0, 0.0) }
            ToneProfile.CINEMATIC -> { profilePaperK = 1.18; profileSCurve = 0.04; profileToeLift = 0.025; profileShoulder = 0.14; profileRGBShift = doubleArrayOf(0.008, 0.003, -0.006) }
            ToneProfile.PUNCHY -> { profilePaperK = 1.48; profileSCurve = 0.20; profileToeLift = 0.000; profileShoulder = 0.04; profileRGBShift = doubleArrayOf(0.004, 0.0, -0.004) }
            ToneProfile.WARM -> { profilePaperK = 1.34; profileSCurve = 0.11; profileToeLift = 0.012; profileShoulder = 0.09; profileRGBShift = doubleArrayOf(0.022, 0.004, -0.026) }
            ToneProfile.COOL -> { profilePaperK = 1.30; profileSCurve = 0.11; profileToeLift = 0.010; profileShoulder = 0.08; profileRGBShift = doubleArrayOf(-0.018, 0.006, 0.020) }
            ToneProfile.LINEAR -> { profilePaperK = 1.05; profileSCurve = 0.00; profileToeLift = 0.000; profileShoulder = 0.00; profileRGBShift = doubleArrayOf(0.0, 0.0, 0.0) }
        }

        val wShift = if (recipe.filmType == FilmType.COLOR) recipe.warmth / 100.0 * 0.16 else 0.0
        val tShift = if (recipe.filmType == FilmType.COLOR) recipe.tint / 100.0 * 0.14 else 0.0
        val colorShift = doubleArrayOf(
            wShift + 0.45 * tShift + if (recipe.filmType == FilmType.COLOR) profileRGBShift[0] else 0.0,
            -0.90 * tShift + if (recipe.filmType == FilmType.COLOR) profileRGBShift[1] else 0.0,
            -wShift + 0.45 * tShift + if (recipe.filmType == FilmType.COLOR) profileRGBShift[2] else 0.0
        )

        fun zonalShift(c: Int, y: Double): Double {
            if (recipe.filmType == FilmType.BW) return 0.0
            val sW = (1 - y) * (1 - y); val mW = 4 * y * (1 - y); val hW = y * y
            val w = sW * (recipe.shadowWarmth / 50.0 * 0.09) + mW * (recipe.midWarmth / 50.0 * 0.09) + hW * (recipe.highWarmth / 50.0 * 0.09)
            val t = sW * (recipe.shadowTint / 50.0 * 0.08) + mW * (recipe.midTint / 50.0 * 0.08) + hW * (recipe.highTint / 50.0 * 0.08)
            return when (c) { 0 -> w + 0.45 * t; 1 -> -0.90 * t; else -> -w + 0.45 * t }
        }

        val brightShift = recipe.brightness / 100.0 * 0.28
        val contrastK = profileSCurve + (recipe.contrast / 100.0) * 0.22
        val hiAmt = recipe.highlights / 100.0 * 0.24
        val shAmt = recipe.shadows / 100.0 * 0.24
        val whAmt = recipe.whites / 100.0 * 0.16
        val blAmt = recipe.blacks / 100.0 * 0.16
        val paperK = (profilePaperK + (recipe.contrast / 100.0) * 0.22).coerceIn(0.65, 2.1)
        val denom = 10.0.pow(paperK) - 1.0

        val result = JSONObject().apply {
            put("ToneCurvePV2012", JSONArray().put(0).put(0).put(255).put(255))
            put("MaskGroupBasedCorrections", JSONArray())
            put("ConvertToGrayscale", recipe.filmType == FilmType.BW)
            put("Saturation", if (recipe.filmType == FilmType.BW) 0.0 else recipe.saturation)
            put("Exposure2012", 0.0)
        }

        val keys = arrayOf("ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue")
        for (c in 0..2) {
            val dB = dBlack[c]; val dSpan = max(0.10, dWhite[c] - dB)
            val gLayer = layerGamma[c]; val cShift = colorShift[c]
            val target = DoubleArray(256)
            for (xi in 0..255) {
                val lin = max(1e-5, srgbToLinear(xi / 255.0))
                val D = -log10(lin)
                var u = (D - dB) / dSpan
                if (u > 1.0) { val ex = u - 1.0; u = 1.0 + 0.08 * ex / (ex + 0.08) }
                else if (u < 0.0) { val ex = -u; u = -0.06 * ex / (ex + 0.06) }
                var uAdj = u.coerceIn(0.0, 1.0).pow(gLayer)
                uAdj = (uAdj + brightShift + cShift).coerceIn(-0.10, 1.15)
                val linScene = (10.0.pow(paperK * min(1.15, max(0.0, uAdj))) - 1.0) / denom
                var y = linearToSRGB(linScene.coerceIn(0.0, 1.0))
                if (profileShoulder > 0 && y > 0.65) {
                    val t = (y - 0.65) / 0.35
                    y -= profileShoulder * t * t * (1.0 - 0.35 * t) * 0.25
                }
                y = sCurve(y, contrastK)
                val hiMask = y * y * (3.0 - 2.0 * y)
                val shMask = (1.0 - y) * (1.0 - y) * (1.0 + 2.0 * y)
                y += hiAmt * hiMask * (1.0 - y * 0.35)
                y += shAmt * shMask * (0.25 + y * 0.75)
                y += whAmt * y * y
                y += blAmt * (1.0 - y) * (1.0 - y)
                y += zonalShift(c, y.coerceIn(0.0, 1.0))
                if (profileToeLift > 0) y = profileToeLift + y * (1.0 - profileToeLift)
                target[xi] = (y * 255.0).coerceIn(0.0, 255.0)
            }
            for (xi in 1..255) if (target[xi] > target[xi - 1]) target[xi] = target[xi - 1]
            val pts = fitSpline(target)
            result.put(keys[c], JSONArray().apply { pts.forEach { put(it) } })
        }
        return result
    }

    fun fitSpline(target: DoubleArray, maxPoints: Int = 28, tolerance: Double = 0.35): DoubleArray {
        if (target.size != 256) return doubleArrayOf(0.0, 255.0, 255.0, 0.0)
        var firstDrop = 0
        while (firstDrop < 254 && target[firstDrop] >= target[0] - 0.5) firstDrop++
        var lastDrop = 255
        while (lastDrop > 1 && target[lastDrop] <= target[255] + 0.5) lastDrop--
        val xs = linkedSetOf(0, 255)
        if (firstDrop in 3..252) xs.add(max(1, firstDrop - 1))
        if (lastDrop in 3..252) xs.add(min(254, lastDrop + 1))
        val mid = (firstDrop + lastDrop) / 2
        if (mid in 2..253) xs.add(mid)
        var sorted = xs.sorted()

        while (sorted.size < maxPoints) {
            val pts = DoubleArray(sorted.size * 2)
            for (i in sorted.indices) {
                val x = sorted[i]
                pts[2 * i] = x.toDouble()
                pts[2 * i + 1] = (target[x] * 10.0).roundToInt() / 10.0
            }
            val lut = CurveTable.fromSpline(pts).data
            var worstErr = 0.0; var worstX = -1
            for (x in 1..254) {
                if (xs.contains(x)) continue
                val idx = ((x / 255.0) * CurveTable.N).roundToInt().coerceIn(0, CurveTable.N)
                val pred = lut[idx] * 255.0
                val err = abs(pred - target[x])
                if (err > worstErr) { worstErr = err; worstX = x }
            }
            if (worstErr <= tolerance || worstX < 0) break
            xs.add(worstX)
            sorted = xs.sorted()
        }
        val out = DoubleArray(sorted.size * 2)
        for (i in sorted.indices) {
            val x = sorted[i]
            out[2 * i] = x.toDouble()
            out[2 * i + 1] = (target[x] * 10.0).roundToInt() / 10.0
        }
        return out
    }
}
