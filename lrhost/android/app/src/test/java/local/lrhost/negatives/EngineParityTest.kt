package local.lrhost.negatives

import local.lrhost.negatives.engine.*
import local.lrhost.negatives.state.Seen
import local.lrhost.negatives.state.compareNames
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import kotlin.math.abs

class EngineParityTest {

    /** A photo that was cut off goes on where it stopped; when it is another photo by now, it starts again. */
    @Test
    fun aCutDownloadGoesOnWhereItStopped() {
        val dir = java.nio.file.Files.createTempDirectory("parts").toFile()
        val asked = java.util.Collections.synchronizedList(ArrayList<String>())
        val answers = listOf(
            "HTTP/1.1 200 OK\r\nETag: \"a\"\r\nContent-Length: 10\r\n\r\n0123",
            "HTTP/1.1 206 Partial Content\r\nETag: \"a\"\r\nContent-Range: bytes 4-9/10\r\nContent-Length: 6\r\n\r\n456789",
            "HTTP/1.1 200 OK\r\nETag: \"b\"\r\nContent-Length: 5\r\n\r\nother",
            "HTTP/1.1 530 Gone\r\nContent-Length: 0\r\n\r\n",
            "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        val server = java.net.ServerSocket(0, 5, java.net.InetAddress.getByName("127.0.0.1"))
        val thread = kotlin.concurrent.thread {
            for (a in answers) server.accept().use { c ->
                val lines = c.getInputStream().bufferedReader()
                asked += generateSequence { lines.readLine()?.takeIf { it.isNotEmpty() } }.joinToString("\n").lowercase()
                c.getOutputStream().apply { write(a.replace("\r\n\r\n", "\r\nConnection: close\r\n\r\n").toByteArray()); flush() }
            }
        }
        val part = java.io.File(dir, ".E.RAF.part"); val mark = java.io.File(dir, ".E.RAF.part.tag")
        fun get() = runCatching { kotlinx.coroutines.runBlocking { SyncClient.fetchOnce("http://127.0.0.1:${server.localPort}/x", part, mark, { true }, null) } }.exceptionOrNull()
        try {
            assertNotNull(get()); assertEquals("0123", part.readText())
            assertNull(get()); assertEquals("0123456789", part.readText())
            assertTrue(asked[1], asked[1].contains("range: bytes=4-") && asked[1].contains("if-range: \"a\""))
            assertNull(get()); assertEquals("other", part.readText()); assertEquals("\"b\"", mark.readText())
            assertFalse("a server in trouble is worth another try", get() is SyncClient.Refused); assertEquals("other", part.readText())
            mark.delete(); assertTrue(get() is SyncClient.Refused)
        } finally { server.close(); thread.join(2000); dir.deleteRecursively() }
    }

    @Test
    fun onlyThePermanentAddressOfThisMiniPcIsTakenOver() {
        val key = "/abcdefghijklmnopqrstuvwxyz"; val temp = "https://a-b.trycloudflare.com$key"; val good = "https://box.example.net:10000$key"
        val home = { a: String?, b: String -> local.lrhost.negatives.state.homeAddress(a, b) }
        assertEquals(good, home(good, temp))
        for (bad in listOf(null, "", temp, "http://box.example.net$key", "https://box.example.net/another-key-of-some-length", "https://me@box.example.net$key", "::")) assertNull(bad, home(bad, temp))
        assertNull(home(good, good))
        val why = { e: Throwable?, c: Int, a: String, n: Boolean -> local.lrhost.negatives.state.explainLost(e, c, a, n) }
        assertTrue(why(null, 0, good, false).startsWith("No internet"))
        assertTrue(why(null, 530, temp, true).contains("temporary"))
        assertTrue(why(null, 404, good, true).contains("key"))
        assertTrue(why(null, 0, "http://100.1.2.3:8790", true).contains("Tailscale"))
        assertNull(SyncClient.problem(206, "/x", true)); assertTrue(SyncClient.problem(404, "/k/sync/raw", false) is SyncClient.Refused); assertFalse(SyncClient.problem(404, "/fast/x", false) is SyncClient.Refused)
        assertEquals(Pair(4L, 10L), SyncClient.span("bytes 4-9/10")); assertNull(SyncClient.span("bytes */10"))
    }

    @Test
    fun gainMapPaddingDoesNotShiftRows() {
        val a = byteArrayOf(1, 2, 3, 4, 5, 6)
        assertSame(a, Exporter.gainMapRows(a, 3, 2, 3).array())
        assertArrayEquals(byteArrayOf(1, 2, 3, 0, 4, 5, 6, 0), Exporter.gainMapRows(a, 3, 2, 4).array())
        assertThrows(IllegalArgumentException::class.java) { Exporter.gainMapRows(a, 3, 2, 2) }
    }

    @Test
    fun invalidStoredDepthCannotSelectAnIncompatiblePixelLayout() {
        val opts = ExportOptions.fromJson(JSONObject()
            .put("format", "JPEG").put("depth", JSONObject().put("JPEG", 16))
            .put("long", -5).put("quality", 2).put("sharpen", -1))
        assertEquals(8, opts.bits)
        assertEquals(0, opts.longEdge)
        assertEquals(1.0, opts.quality, 0.0)
        assertEquals(0.0, opts.sharpen, 0.0)
        assertEquals(Pair(1200, 1), opts.copy(longEdge = 1200).targetSize(6000, 1))
        assertEquals(16, opts.copy(format = ExportFormat.TIFF).bits)
    }


    private fun syntheticAnalysis(): FilmLab.Analysis {
        // Simulated C-41 orange-mask negative densities: R lower base density, G medium, B highest orange mask
        val qs = FilmLab.Analysis.QUANTILES
        val r = qs.map { q -> 1.35 - 0.85 * q }
        val g = qs.map { q -> 1.65 - 0.90 * q }
        val b = qs.map { q -> 1.95 - 0.92 * q }
        return FilmLab.Analysis(listOf(r, g, b))
    }

    @Test
    fun filmLabColorInversionIsMonotonicAndValid() {
        val recipe = FilmLab.Recipe(
            filmType = FilmLab.FilmType.COLOR,
            toneProfile = FilmLab.ToneProfile.STANDARD,
            analysis = syntheticAnalysis()
        )
        val dev = FilmLab.developSettings(recipe)
        assertFalse(dev.optBoolean("ConvertToGrayscale", true))
        for (ch in listOf("ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue")) {
            val pts = flatCurve(dev.optJSONArray(ch))
            assertTrue("$ch should have >= 6 points", pts.size >= 6)
            assertTrue("$ch should be converted curve", isConvertedCurve(pts))
            // Inverted negative -> positive: y at x=0 > y at x=255
            assertTrue("$ch startY > endY", pts[1] > pts[pts.size - 1])
            for (i in 2 until pts.size step 2) {
                assertTrue("$ch x strictly increasing", pts[i] > pts[i - 2])
                assertTrue("$ch y non-increasing (monotonic)", pts[i + 1] <= pts[i - 1] + 0.2)
            }
        }
    }

    @Test
    fun filmLabBwProducesIdenticalNeutralChannels() {
        val recipe = FilmLab.Recipe(
            filmType = FilmLab.FilmType.BW,
            toneProfile = FilmLab.ToneProfile.PUNCHY,
            warmth = 25.0,
            shadowWarmth = 15.0,
            analysis = syntheticAnalysis()
        )
        val dev = FilmLab.developSettings(recipe)
        assertTrue(dev.optBoolean("ConvertToGrayscale", false))
        assertEquals(0.0, dev.optDouble("Saturation", 99.0), 1e-6)
        val r = flatCurve(dev.optJSONArray("ToneCurvePV2012Red"))
        val g = flatCurve(dev.optJSONArray("ToneCurvePV2012Green"))
        val b = flatCurve(dev.optJSONArray("ToneCurvePV2012Blue"))
        assertTrue(r.contentEquals(g))
        assertTrue(g.contentEquals(b))
    }

    @Test
    fun filmLabRecipeJsonRoundTripMatchesIosWireFormat() {
        val orig = FilmLab.Recipe(
            filmType = FilmLab.FilmType.COLOR,
            toneProfile = FilmLab.ToneProfile.CINEMATIC,
            borderBuffer = 8.5,
            autoColor = 82.0,
            brightness = 12.0,
            contrast = 18.0,
            warmth = -7.0,
            tint = 4.0,
            shadowWarmth = -6.0,
            highWarmth = 9.0,
            saturation = 14.0,
            analysis = syntheticAnalysis()
        )
        val parsed = FilmLab.Recipe.fromJson(JSONObject(orig.toJson().toString()))
        assertNotNull(parsed)
        assertEquals(orig.filmType, parsed!!.filmType)
        assertEquals(orig.toneProfile, parsed.toneProfile)
        assertEquals(orig.borderBuffer, parsed.borderBuffer, 1e-6)
        assertEquals(orig.brightness, parsed.brightness, 1e-6)
        assertEquals(orig.shadowWarmth, parsed.shadowWarmth, 1e-6)
        assertEquals(3, parsed.analysis!!.density.size)
        assertEquals(FilmLab.Analysis.QUANTILES.size, parsed.analysis!!.density[0].size)
    }

    @Test
    fun robertsonWhiteBalanceRoundTrip() {
        for ((t, tint) in listOf(3200.0 to 5.0, 5500.0 to 0.0, 6500.0 to -18.0, 9000.0 to 22.0)) {
            val xy = tt2xy(t, tint)
            val back = xy2tt(xy)
            assertTrue("Temp $t -> ${back[0]}", abs(back[0] - t) < 3.0)
            assertTrue("Tint $tint -> ${back[1]}", abs(back[1] - tint) < 0.25)
        }
    }

    @Test
    fun framingAndCropRatioStayWithinUnitSquare() {
        val f = Framing(angle = 7.5, stretch = 12.0)
        val m = f.mapping(1.5)
        for (u in listOf(0.0, 0.5, 1.0)) {
            for (v in listOf(0.0, 0.5, 1.0)) {
                val (su, sv) = m.sample(u, v)
                assertTrue("su=$su out of bounds", su in -1e-6..1.0 + 1e-6)
                assertTrue("sv=$sv out of bounds", sv in -1e-6..1.0 + 1e-6)
            }
        }
        val box = CropRatio.SQUARE.fit(0.0, 0.0, 1.0, 1.0, 6000, 4000, rot = 0, portrait = false)
        assertEquals(4000.0 / 6000.0, box[2] - box[0], 1e-6)
        assertEquals(1.0, box[3] - box[1], 1e-6)
    }

    @Test
    fun shellParserAndMagickMprSplitterParity() {
        val cmd = """/usr/bin/magick "/state/in file.tif" -write mpr:orig +delete ( mpr:orig -crop 100x100+0+0 -write info: +delete ) ( mpr:orig -crop 100x100+10+10 -write info: +delete ) mpr:orig -format "%[mean]" info: > "/state/out.txt" 2> /state/err.txt"""
        val parsed = parseShellCommand(cmd)
        assertEquals("/state/out.txt", parsed.out)
        assertEquals("/state/err.txt", parsed.err)
        assertEquals("/usr/bin/magick", parsed.args.first())
        assertEquals("/state/in file.tif", parsed.args[1])

        val split = splitMagickMpr(parsed.args.drop(1))
        assertNotNull(split)
        assertEquals(3, split!!.size)
    }

    @Test
    fun xmpAndTiffAndExifGenerationAreValid() {
        val info = RawInfo(JSONObject().apply {
            put("make", "FUJIFILM"); put("model", "X-T4")
            put("width", 6240); put("height", 4160)
            put("iso", 160.0); put("shutter", 0.008); put("aperture", 4.0); put("focal", 60.0)
            put("time", 1735200000L); put("lens", "XF60mmF2.4 R Macro")
        })
        val ex = exifBlock(info)
        assertEquals('I'.code.toByte(), ex[0])
        assertEquals('I'.code.toByte(), ex[1])
        assertEquals(42.toByte(), ex[2])

        val tiff = plainTiff(Pixels(4, 3, ByteArray(4 * 3 * 3)), null)
        assertEquals('I'.code.toByte(), tiff[0])
        assertTrue(tiff.size > 4 * 3 * 3)

        val settings = JSONObject().apply {
            put("WhiteBalance", "Custom"); put("Temperature", 4800.4); put("Tint", -12.6)
            put("ToneCurvePV2012Red", JSONArray().put(0).put(255).put(255).put(0))
        }
        val xmp = buildXmp(settings, null)
        assertTrue(xmp.contains("crs:Temperature=\"4800\""))
        assertTrue(xmp.contains("crs:Tint=\"-13\""))
        assertTrue(xmp.contains("<crs:ToneCurvePV2012Red>"))
    }

    private val sharedPrint = "1 0.412346 0.31 0.123457 0.0101452 1.18022 -0.0239215 0.0185394 0.888608 -0.00496018 -0.0312 1.234e-05 4 1 0 -0.5 0.765432 0.95 0.12 -0.3 0.25 0 0.2 -0.1 0.5 0 0.05 0.1 -0.2 0.3 0"

    /** native/test/Audit.swift holds the same text: an edit made on an iPhone must read the same here, and the other way round. */
    @Test
    fun filmLab2EditIsTheSameTextOnEveryDevice() {
        fun arr(vararg x: Double) = JSONArray().apply { x.forEach { put(it) } }
        val s = JSONObject()
            .put("ToneCurvePV2012", arr(0.0, 0.0, 255.0, 255.0))
            .put("ToneCurvePV2012Red", arr(0.0, 255.0, 12.3, 250.1, 255.0, 0.4))
            .put("ToneCurvePV2012Green", arr(0.0, 254.9, 255.0, 0.0))
            .put("ToneCurvePV2012Blue", arr(0.0, 255.0, 128.0, 100.2, 255.0, 0.0))
            .put(FilmPrint.KEY, "269793 $sharedPrint")
        val p = FilmPrint.of(JSONObject(s.toString()))
        assertNotNull(p)
        assertEquals(sharedPrint, p!!.text)
        assertEquals("Kodak film", p.film)
        assertEquals(FilmPrint.Look.KODAK, p.look)
        s.remove(FilmPrint.KEY)
        p.write(s)
        assertEquals("269793 $sharedPrint", s.getString(FilmPrint.KEY))
        // another edit of the curves wins over the film print; "" switches it off; Lightroom never sees it
        assertFalse(buildXmp(s, null).contains(FilmPrint.KEY))
        assertNull(FilmPrint.of(JSONObject(s.toString()).put("ToneCurvePV2012Red", arr(0.0, 255.0, 255.0, 0.0))))
        assertNull(FilmPrint.of(JSONObject(s.toString()).put(FilmPrint.KEY, "")))
        assertNull(FilmPrint.parse("1 2 3"))
        for (version in listOf("2", "3", "4")) {
            val current = version + sharedPrint.drop(1)
            assertEquals(current, FilmPrint.parse(current)!!.text)
            assertEquals(version != "4", FilmPrint.parse(current)!!.old)
        }
        assertNull(FilmPrint.parse("5" + sharedPrint.drop(1)))
        assertNull(FilmPrint.parse("2.5" + sharedPrint.drop(1)))
        for ((index, bad) in listOf(1 to "0", 12 to "-1", 12 to "6", 13 to "0.5", 14 to "2", 15 to "20", 17 to "0", 18 to "NaN")) {
            val fields = sharedPrint.split(' ').toMutableList()
            fields[index] = bad
            assertNull(FilmPrint.parse(fields.joinToString(" ")))
        }
        val fx = "4" + sharedPrint.drop(1) + " 0 0 0 0 0 1 -1 0.6 0.15"
        val repaired = FilmPrint.parse(fx)!!
        assertEquals(fx, repaired.text)
        assertEquals(72 + 512 + 4096 + 60 * 32768 + 15 * 4194304, FilmPrint.fileQuality(JSONObject(s.toString()).also { repaired.write(it) }, true, true))
        // dust and hairs: the same text as Film.swift
        val dust = "1 0.25000 0.50000 0.25000 0.50000 0.002500 0.10000 0.20000 0.30000 0.40000 0.001000"
        val spotty = JSONObject(s.toString()).also { DustMarks().write(it); assertFalse(it.has(DustMarks.KEY)) }.put(DustMarks.KEY, dust)
        val pointed = DustMarks.of(spotty)
        assertEquals(dust, pointed.text)
        assertEquals(1, pointed.hit(0.2, 0.3, 2 / 3.0)); assertEquals(0, pointed.hit(0.251, 0.5, 2 / 3.0)); assertEquals(-1, pointed.hit(0.2, 0.31, 2 / 3.0))
        assertFalse(buildXmp(spotty, null).contains(DustMarks.KEY))
        DustMarks().write(spotty)
        assertTrue(spotty.has(DustMarks.KEY)); assertEquals("", DustMarks.text(spotty))
        assertEquals(1, DustMarks.of(JSONObject().put(DustMarks.KEY, "1 0.5 0.5 0.5 0.5 0.01 2 0 0 0 0.1 1 1")).list.size)
        // curves, mixer, light and detail: the same text as Film.swift, kept apart from the numbers so older versions still open the photo
        val tools = "1;tone=2;curve=0.0000,0.0700,0.2500,0.1900,1.0000,1.0000;blue=0.0000,0.0000,0.5000,0.4600,1.0000,1.0000;mix=0,0,0,0.12,-0.3,0,0,0,0,0,0,0,0,0,0,-0.25,0.4,-0.1,0,0,0,0,0,0;vibrance=0.35;middle=0.62;clarity=-0.2;radius=5;even=1;light=1,0.4123,0.5,0.2,0.3,0.6,0.75,0,-0.1;light=2,0.5,0,0.5,1.02,0.6,-0.5,0,0"
        val darkroom = FilmPrint.parse("4" + sharedPrint.drop(1) + "|" + tools)!!
        assertEquals(tools, darkroom.tools.text)
        assertEquals("4" + sharedPrint.drop(1) + "|" + tools, darkroom.text)
        val stored = JSONObject(s.toString()).also { darkroom.write(it) }
        assertEquals(tools, stored.getString(PrintTools.KEY)); assertFalse(stored.getString(FilmPrint.KEY).contains('|'))
        assertEquals(darkroom.text, FilmPrint.of(stored)!!.text)
        assertFalse(buildXmp(stored, null).contains(PrintTools.KEY))
        darkroom.with(PrintTools()).write(stored); assertEquals("", stored.getString(PrintTools.KEY))
        assertEquals(PrintTools(), PrintTools.parse("1;curve=0,x")); assertEquals(0.5, PrintTools.parse("1;later=3,4;sharp=0.5").sharp, 0.0)
        assertTrue(darkroom.tools.spatial); assertFalse(darkroom.tools.colourOnly.spatial)
        // another photo's look comes without its dodges and burns
        assertEquals(emptyList<PrintTools.Light>(), FilmPrint.parse("4" + sharedPrint.drop(1))!!.withLookOf(darkroom).tools.lights)
        for (rot in 0..3) for (f in listOf(Framing(), Framing(4.0, 10.0))) {
            val req = local.lrhost.negatives.gpu.DevelopRenderer.DrawRequest("x", null, 0.1f, 0.05f, 0.9f, 0.8f, rot, f, 1.4, 3f, 40f, -25f)
            val at = local.lrhost.negatives.gpu.DevelopRenderer.viewPoint(req, 6000, 4000, 1000, 1400, 0.43, 0.52)!!
            val back = local.lrhost.negatives.gpu.DevelopRenderer.photoPoint(req, 6000, 4000, 1000, 1400, at.first, at.second)!!
            assertEquals(0.43, back.first, 1e-4); assertEquals(0.52, back.second, 1e-4)
        }
        // the newest sliders, and rows of the first version
        val newer = "$sharedPrint 0.4 -0.5 0.1 -0.2 0.25"
        assertEquals(newer, FilmPrint.parse(newer)!!.text)
        assertEquals(-0.2, FilmPrint.parse(newer)!![FilmPrint.Slider.HIGHLIGHT_TINT], 0.0)
        assertEquals(sharedPrint, FilmPrint.parse("$sharedPrint 0 0 0 0 0")!!.text)
        assertNull(FilmPrint.parse("$sharedPrint 0"))
        // the user's own style travels as a slider preset
        val style = SliderPreset.fromJson(JSONObject(FilmPrint.parse(newer)!!.preset("Mine").toJson().toString()))
        assertTrue(style.isFilmStyle)
        val worn = FilmPrint.parse(sharedPrint)!!.with(FilmPrint.Slider.EXPOSURE, 1.0).with(FilmPrint.Slider.SKIES, 0.9).withStyle(style)
        assertEquals(FilmPrint.parse(newer)!!.with(FilmPrint.Slider.EXPOSURE, 1.0).withDetail(FilmPrint.USUAL_DETAIL).text, worn.text)
        // Scan Detail: 70 % unless changed, and only for Film Lab 2
        assertEquals(70.0, FilmPrint.parse(sharedPrint)!!.detail, 1e-9)
        assertEquals(100.0, FilmPrint.parse(sharedPrint)!!.withDetail(100.0).detail, 1e-9)
        assertEquals(72, FilmPrint.rawQuality(JSONObject(s.toString()).also { FilmPrint.parse(sharedPrint)!!.write(it) }, true))
        assertEquals(1, FilmPrint.rawQuality(JSONObject(), true))
        // warmth means toning in black and white, so it does not carry over
        assertEquals(0.0, FilmPrint.parse(sharedPrint)!!.withBw(true)[FilmPrint.Slider.WARMTH], 0.0)
    }

    @Test
    fun filmLab2SlidersCopyAndReset() {
        val mine = FilmPrint.parse(sharedPrint)!!
        val other = mine.with(FilmPrint.Look.FUJI).with(FilmPrint.Slider.SKIES, 0.4).with(FilmPrint.Slider.EXPOSURE, 1.0)
        val recipe = FilmLab.Recipe(analysis = syntheticAnalysis(), print = mine.text)
        val copied = FilmPrint.parse(recipe.withLookFrom(FilmLab.Recipe(print = other.text)).print)!!
        assertEquals(FilmPrint.Look.FUJI, copied.look)
        assertEquals(0.4, copied[FilmPrint.Slider.SKIES], 1e-9)
        assertEquals(mine.value(1), copied.value(1), 1e-9)
        assertEquals(mine.value(16), copied.value(16), 1e-9)
        assertEquals(0.5, other.reset()[FilmPrint.Slider.LIGHT], 0.0)
        assertEquals(0.75, FilmPrint.parse("3" + sharedPrint.drop(1))!!.reset()[FilmPrint.Slider.LIGHT], 0.0)
        assertEquals(0.0, other.reset()[FilmPrint.Slider.SKIES], 0.0)
        assertEquals(mine.text, FilmLab.Recipe.fromJson(JSONObject(recipe.toJson().toString()))!!.print)
        assertNull(FilmLab.Recipe.fromJson(FilmLab.Recipe().toJson())!!.print)
        for ((x, t) in listOf(0.0 to "0", 1.0 to "1", -0.5 to "-0.5", 1e-5 to "1e-05", 123456.7 to "123457", 1234567.0 to "1.23457e+06", 9.9999996 to "10")) assertEquals(t, FilmPrint.number(x))
    }

    @Test
    fun tapsLandOnTheRightSpotOfThePhoto() {
        fun req(rot: Int, l: Float = 0f, t: Float = 0f, r: Float = 1f, b: Float = 1f, zoom: Float = 1f) = local.lrhost.negatives.gpu.DevelopRenderer.DrawRequest(
            photoId = "x", plan = null, cropLeft = l, cropTop = t, cropRight = r, cropBottom = b, rot = rot, framing = Framing(), aspect = 1.5, zoom = zoom)
        fun at(q: local.lrhost.negatives.gpu.DevelopRenderer.DrawRequest, x: Float, y: Float) = local.lrhost.negatives.gpu.DevelopRenderer.photoPoint(q, 3000, 2000, 1000, 2000, x, y)
        // a 3:2 photo on a tall screen is 1000 x 667 in the middle: above it is nothing
        assertNull(at(req(0), 500f, 100f))
        val c = at(req(0), 500f, 1000f)!!
        assertEquals(0.5, c.first, 1e-3); assertEquals(0.5, c.second, 1e-3)
        val corner = at(req(0), 1f, 668f)!!
        assertEquals(0.0, corner.first, 0.01); assertEquals(0.0, corner.second, 0.01)
        // turned a quarter: 1000 x 1500, the top left of the screen is the bottom left of the photo
        val turned = at(req(1), 5f, 255f)!!
        assertEquals(0.0, turned.first, 0.01); assertEquals(1.0, turned.second, 0.01)
        // cropped to the right half
        assertEquals(0.75, at(req(0, l = 0.5f), 500f, 1000f)!!.first, 1e-3)
        // zoomed in twice: the left edge shows a quarter in
        assertEquals(0.25, at(req(0, zoom = 2f), 0.5f, 1000f)!!.first, 0.01)
    }

    /** The plug-in's colour models are Camera Calibration sliders: the same numbers as web/camraw.js, and greys stay grey. */
    @Test
    fun colourModelsMatchTheOtherApps() {
        fun check(settings: String, vararg want: Double) {
            val m = calibration(JSONObject(settings))!!
            for (i in 0..8) assertEquals(want[i], m[i], 1e-5)
            for (r in 0..2) assertEquals(1.0, m[3 * r] + m[3 * r + 1] + m[3 * r + 2], 1e-12)
        }
        check("""{"RedHue":15,"RedSaturation":-10,"BlueHue":-15}""", 1.01384, 0.08695, -0.10079, 0.03734, 0.88622, 0.07644, -0.01069, 0.01514, 0.99555)
        check("""{"GreenHue":-70,"GreenSaturation":60,"BlueSaturation":100}""", 1.34086, 0.08706, -0.42792, 0.0025, 1.30438, -0.30688, -0.05116, -0.423, 1.47416)
        assertNull(calibration(JSONObject()))
        assertNull(calibration(JSONObject("""{"RedHue":0}""")))
    }

    @Test
    fun whatTheMiniPcFoundOutIsKeptAndTheNewestWins() {
        val j = JSONObject("""{"look":[-0.1,-3,-4,-5],"film":2,"auto":"3 1 1","rot":1}""")
        val s = Seen.of(j)
        assertEquals(listOf(-0.1f, -3f, -4f, -5f), s.look)
        assertEquals(2, s.film)
        assertEquals(s, Seen.of(JSONObject().also(s::write)))
        assertEquals(s, s.with(Seen()))
        assertEquals(5, s.with(Seen(film = 5)).film)
        // broken or missing answers count as unknown
        assertEquals(Seen(), Seen.of(JSONObject("""{"look":[1,2,3],"film":null,"auto":null}""")))
        assertEquals(Seen(), Seen.of(JSONObject("""{"look":[1,2,3,"x"]}""")))
    }

    @Test
    fun previewsOfBothKindsOfMiniPcAreUnderstood() {
        val b = java.util.Base64.getEncoder().encodeToString(byteArrayOf(1, 2, 3))
        val (now, more) = SyncClient.readPreviews(JSONObject("""{"photos":{"a.RAF":{"jpg":"$b","tag":"u7","rot":3},"b.RAF":{"jpg":"$b","tag":"a1"}},"more":true}"""))
        assertTrue(more)
        assertEquals(3, now["a.RAF"]!!.rot); assertEquals("u7", now["a.RAF"]!!.tag); assertEquals(0, now["b.RAF"]!!.rot)
        val (again, _) = SyncClient.readPreviews(JSONObject(SyncClient.writePreviews(now)))
        assertEquals(now.keys, again.keys)
        assertEquals("a1", again["b.RAF"]!!.tag); assertArrayEquals(byteArrayOf(1, 2, 3), again["a.RAF"]!!.jpg)
        val (old, end) = SyncClient.readPreviews(JSONObject("""{"a.RAF":"$b"}"""))
        assertFalse(end)
        assertNull(old["a.RAF"]!!.tag); assertArrayEquals(byteArrayOf(1, 2, 3), old["a.RAF"]!!.jpg)
    }

    @Test
    fun photosAreInTheOrderTheyWereScanned() {
        assertEquals(listOf("DSCF9.RAF", "DSCF10.RAF", "dscf11.raf", "DSCF100.RAF"), listOf("DSCF100.RAF", "dscf11.raf", "DSCF9.RAF", "DSCF10.RAF").sortedWith(::compareNames))
    }
}
