package local.lrhost.negatives.engine

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.min

// Writes a DNG: untouched sensor data + camera profile + Lightroom develop XMP + embedded JPEG preview.
// Exact port of lrhost/native/engine/DNG.swift.

private val TIFF_SIZES = mapOf(1 to 1, 2 to 1, 3 to 2, 4 to 4, 5 to 8, 7 to 1, 10 to 8, 11 to 4, 12 to 8)

private fun ByteArrayOutputStream.le16(v: Int) {
    write(v and 0xFF)
    write((v ushr 8) and 0xFF)
}

private fun ByteArrayOutputStream.le32(v: Int) {
    le16(v and 0xFFFF)
    le16((v ushr 16) and 0xFFFF)
}

private fun ByteArray.set32LE(o: Int, v: Int) {
    for (k in 0..3) this[o + k] = ((v ushr (8 * k)) and 0xFF).toByte()
}

private fun rint(v: Double): Int = floor(v + 0.5).toInt()

class TiffIfd {
    class Entry(val type: Int, val n: Int, val d: ByteArray, var at: Int = 0)
    val t = LinkedHashMap<Int, Entry>()
    var off = 0

    fun set(tag: Int, type: Int, d: ByteArray): TiffIfd {
        t[tag] = Entry(type, d.size / (TIFF_SIZES[type] ?: 1), d)
        return this
    }

    fun set(tag: Int, s: String): TiffIfd = set(tag, 2, s.toByteArray(Charsets.UTF_8) + byteArrayOf(0))

    fun set(tag: Int, type: Int, v: DoubleArray): TiffIfd {
        val out = ByteArrayOutputStream()
        for (x in v) {
            when (type) {
                3 -> out.le16(x.toInt())
                4 -> out.le32(x.toInt())
                1, 7 -> out.write(x.toInt() and 0xFF)
                else -> {
                    val denom = if (x == floor(x)) 1.0 else if (type == 5) (if (x > 4000) 1000.0 else 1e6) else 1e4
                    out.le32(rint(x * denom))
                    out.le32(denom.toInt())
                }
            }
        }
        return set(tag, type, out.toByteArray())
    }

    fun set(tag: Int, type: Int, vararg v: Int): TiffIfd = set(tag, type, DoubleArray(v.size) { v[it].toDouble() })

    fun write(o: ByteArray) {
        val h = ByteArrayOutputStream()
        h.le16(t.size)
        for (k in t.keys.sorted()) {
            val e = t[k]!!
            h.le16(k); h.le16(e.type); h.le32(e.n)
            if (e.at > 0) {
                h.le32(e.at)
                System.arraycopy(e.d, 0, o, e.at, e.d.size)
            } else {
                h.write(e.d)
                for (pad in 0 until (4 - e.d.size)) h.write(0)
            }
        }
        h.le32(0)
        val hb = h.toByteArray()
        System.arraycopy(hb, 0, o, off, hb.size)
    }
}

private fun layoutTiff(main: TiffIfd, data: ByteArray, tiled: Triple<TiffIfd, IntArray, Int>?, exif: TiffIfd?): ByteArray {
    if (tiled != null) main.set(330, 4, 0)
    if (exif != null) main.set(34665, 4, 0)
    main.set(273, 4, 0).set(279, 4, data.size)
    if (tiled != null) {
        val (ifd, tiles, _) = tiled
        ifd.set(324, 4, DoubleArray(tiles.size) { 0.0 })
            .set(325, 4, DoubleArray(tiles.size) { tiles[it].toDouble() })
    }
    val all = buildList {
        add(main)
        if (tiled != null) add(tiled.first)
        if (exif != null) add(exif)
    }
    var p = 8
    for (x in all) {
        x.off = p
        p += 2 + 12 * x.t.size + 4
        for (k in x.t.keys.sorted()) {
            val e = x.t[k]!!
            if (e.d.size > 4) {
                e.at = p
                p += e.d.size + (e.d.size and 1)
            }
        }
    }
    p = (p + 15) and 15.inv()
    val at = p
    p += data.size
    main.t[273]!!.d.set32LE(0, at)
    if (tiled != null) {
        p = (p + 15) and 15.inv()
        var q = p
        val (ifd, tiles, _) = tiled
        for (i in tiles.indices) {
            ifd.t[324]!!.d.set32LE(4 * i, q)
            q += tiles[i]
        }
        main.t[330]!!.d.set32LE(0, ifd.off)
    }
    if (exif != null) main.t[34665]!!.d.set32LE(0, exif.off)
    val o = ByteArray(p)
    val hdr = byteArrayOf(73, 73, 42, 0, 8, 0, 0, 0)
    System.arraycopy(hdr, 0, o, 0, 8)
    all.forEach { it.write(o) }
    System.arraycopy(data, 0, o, at, data.size)
    return o
}

class RawInfo(val j: JSONObject) {
    val w: Int = j.optInt("width", 0)
    val h: Int = j.optInt("height", 0)
    val crop: IntArray = run {
        val arr = j.optJSONArray("crop") ?: j.optJSONArray("inset")
        if (arr != null && arr.length() == 4 && arr.optInt(2) > 0) {
            intArrayOf(arr.optInt(0), arr.optInt(1), arr.optInt(2), arr.optInt(3))
        } else intArrayOf(0, 0, w, h)
    }
    val period: Int = j.optInt("period", 2)
    val white: Int = j.optInt("white", 65535)
    val flip: Int = j.optInt("flip", 0)
    val make: String = j.optString("make", "")
    val model: String = j.optString("model", "")
    val iso: Double = j.optDouble("iso", 0.0)
    val shutter: Double = j.optDouble("shutter", 0.0)
    val aperture: Double = j.optDouble("aperture", 0.0)
    val focal: Double = j.optDouble("focal", 0.0)
    val time: Long = j.optLong("time", 0L)
    val lens: String = j.optString("lens", "")

    val neutral: DoubleArray
        get() {
            val wb = j.optJSONArray("wb")
            val raw = if (wb != null && wb.length() >= 3) {
                val a = doubleArrayOf(wb.optDouble(0, 0.0), wb.optDouble(1, 0.0), wb.optDouble(2, 0.0))
                if (a.all { it > 0 }) a else doubleArrayOf(1.0, 1.0, 1.0)
            } else doubleArrayOf(1.0, 1.0, 1.0)
            val inv = DoubleArray(3) { 1.0 / raw[it] }
            val mx = inv.max()
            return DoubleArray(3) { inv[it] / mx }
        }

    val date: String?
        get() {
            if (time <= 0L) return null
            val sdf = SimpleDateFormat("yyyy:MM:dd HH:mm:ss", Locale.US)
            sdf.timeZone = TimeZone.getDefault()
            return sdf.format(Date(time * 1000L))
        }
}

private fun exifFacts(i: RawInfo): TiffIfd {
    val e = TiffIfd()
    e.set(36864, 7, "0230".toByteArray(Charsets.UTF_8))
    if (i.shutter > 0) e.set(33434, 5, doubleArrayOf(i.shutter))
    if (i.aperture > 0) e.set(33437, 5, doubleArrayOf(i.aperture))
    if (i.iso > 0) e.set(34855, 3, doubleArrayOf(min(65535.0, i.iso)))
    if (i.focal > 0) e.set(37386, 5, doubleArrayOf(i.focal))
    if (i.lens.isNotEmpty()) e.set(42036, i.lens)
    i.date?.let { e.set(36867, it) }
    return e
}

fun exifBlock(i: RawInfo): ByteArray {
    val m = TiffIfd(); val e = exifFacts(i)
    m.set(271, i.make).set(272, i.model).set(274, 3, 1).set(305, "Negatives")
    i.date?.let { m.set(306, it) }
    m.set(34665, 4, 0)
    val all = listOf(m, e)
    var p = 8
    for (x in all) {
        x.off = p; p += 2 + 12 * x.t.size + 4
        for (k in x.t.keys.sorted()) {
            val en = x.t[k]!!
            if (en.d.size > 4) { en.at = p; p += en.d.size + (en.d.size and 1) }
        }
    }
    m.t[34665]!!.d.set32LE(0, e.off)
    val o = ByteArray(p)
    System.arraycopy(byteArrayOf(73, 73, 42, 0, 8, 0, 0, 0), 0, o, 0, 8)
    all.forEach { it.write(o) }
    return o
}

fun plainTiff(im: Pixels, icc: ByteArray?): ByteArray {
    val f = TiffIfd()
    f.set(256, 4, im.w).set(257, 4, im.h).set(258, 3, 8, 8, 8).set(259, 3, 1)
        .set(262, 3, 2).set(277, 3, 3).set(278, 4, im.h).set(284, 3, 1)
    if (icc != null && icc.isNotEmpty()) f.set(34675, 7, icc)
    return layoutTiff(f, im.data, null, null)
}

private fun escXml(s: String): String = s.replace("&", "&amp;").replace("<", "&lt;").replace("\"", "&quot;")
private fun fix6(v: Double): String {
    if (v == floor(v) && abs(v) < 1e15) return v.toLong().toString()
    var s = String.format(Locale.US, "%.6f", v).trimEnd('0')
    if (s.endsWith('.')) s = s.dropLast(1)
    return if (s == "-0") "0" else s
}
private fun seqXml(items: List<String>) = "<rdf:Seq>${items.joinToString("") { "<rdf:li>$it</rdf:li>" }}</rdf:Seq>"

private fun xmpDesc(o: JSONObject): String {
    val at = StringBuilder(); val kids = StringBuilder()
    for (k in o.keys()) {
        val v = o.opt(k)
        if (v == null || v === JSONObject.NULL) continue
        when (v) {
            is Boolean -> at.append("\n crs:$k=\"${if (v) "True" else "False"}\"")
            is Number -> at.append("\n crs:$k=\"${fix6(v.toDouble())}\"")
            is String -> at.append("\n crs:$k=\"${if (k.startsWith("Table_")) v else escXml(v)}\"")
            is JSONArray -> {
                if (v.length() == 0) continue
                if (k.contains("Curve")) {
                    val items = if (v.opt(0) is String) {
                        (0 until v.length()).map { v.optString(it) }
                    } else {
                        (0 until v.length() - 1 step 2).map { "${fix6(v.optDouble(it))}, ${fix6(v.optDouble(it + 1))}" }
                    }
                    kids.append("<crs:$k>${seqXml(items)}</crs:$k>")
                } else {
                    val items = (0 until v.length()).map { idx ->
                        val elem = v.opt(idx)
                        when (elem) {
                            is JSONObject -> "<rdf:Description ${xmpDesc(elem)}</rdf:Description>"
                            is Boolean -> if (elem) "True" else "False"
                            is Number -> fix6(elem.toDouble())
                            else -> escXml(elem?.toString() ?: "")
                        }
                    }
                    kids.append("<crs:$k>${seqXml(items)}</crs:$k>")
                }
            }
            is JSONObject -> {
                val alt = v.optString("alt", "")
                if (v.has("alt")) {
                    if (alt.isNotEmpty()) kids.append("<crs:$k><rdf:Alt><rdf:li xml:lang=\"x-default\">${escXml(alt)}</rdf:li></rdf:Alt></crs:$k>")
                } else if (v.length() > 0) {
                    kids.append("<crs:$k><rdf:Description ${xmpDesc(v)}</rdf:Description></crs:$k>")
                }
            }
        }
    }
    return "$at>$kids"
}

fun buildXmp(settings: JSONObject, look: FilmLook?): String {
    val t = JSONObject(settings.toString())
    t.remove("orientation")
    t.remove(FilmPrint.KEY)
    t.remove(DustMarks.KEY)
    t.remove(PrintTools.KEY)
    val lookObj = t.optJSONObject("Look")
    if (lookObj == null || lookObj.optString("Name", "").isEmpty()) {
        t.remove("Look")
    } else if (look != null) {
        val k = JSONObject(lookObj.toString())
        val g = k.optString("Group", "")
        k.remove("Group")
        if (look.uuid != null) k.put("UUID", look.uuid) else k.remove("UUID")
        for (sk in look.supports.keys()) k.put(sk, look.supports.opt(sk))
        k.put("Copyright", "")
        k.remove("Stubbed")
        val p = k.optJSONObject("Parameters") ?: JSONObject()
        for (pk in look.params.keys()) p.put(pk, look.params.opt(pk))
        k.put("Parameters", p)
        k.put("Group", JSONObject().put("alt", g.ifEmpty { look.group }))
        t.put("Look", k)
        t.put("Table_${look.key}", look.text)
    }
    val b = cropBox(t)
    val hasCrop = b[0] > 0 || b[1] > 0 || b[2] < 1 || b[3] < 1
    t.put("Version", "15.4").put("ProcessVersion", "15.4").put("HasSettings", true)
        .put("HasCrop", hasCrop).put("CropConstrainToWarp", 0)
        .put("AlreadyApplied", false).put("ToneCurveName2012", "Custom")
    if (t.optString("WhiteBalance") == "As Shot") {
        t.remove("Temperature"); t.remove("Tint")
    } else if (settingNum(t, "Temperature") > 0) {
        t.put("Temperature", rint(settingNum(t, "Temperature")))
        t.put("Tint", rint(settingNum(t, "Tint")))
    }
    return "<?xpacket begin=\"\uFEFF\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?><x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:crs=\"http://ns.adobe.com/camera-raw-settings/1.0/\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\"${xmpDesc(t)}</rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end=\"w\"?>"
}

fun makeDng(
    i: RawInfo, rot: Int, p: CameraProfile, neutral: DoubleArray, settings: JSONObject,
    preview: Pixels, jpeg: ByteArray?, look: FilmLook?, tiles: IntArray, tile: Int, packedRaw: ByteArray
): ByteArray {
    val f = TiffIfd()
    val ori = intArrayOf(1, 6, 3, 8)[rot and 3]
    f.set(254, 4, 1).set(256, 4, preview.w).set(257, 4, preview.h).set(258, 3, 8, 8, 8)
        .set(259, 3, if (jpeg != null) 7 else 1).set(262, 3, if (jpeg != null) 6 else 2)
        .set(271, i.make).set(272, i.model).set(274, 3, ori).set(277, 3, 3)
        .set(278, 4, preview.h).set(284, 3, 1).set(305, "lrhost")
        .set(700, 1, buildXmp(settings, look).toByteArray(Charsets.UTF_8))
        .set(50706, 1, 1, 4, 0, 0).set(50707, 1, 1, 3, 0, 0)
        .set(50708, p.camera.ifEmpty { "${i.make} ${i.model}" })
        .set(50728, 5, neutral).set(50730, 10, 0).set(50731, 5, 1).set(50732, 5, 1).set(50734, 5, 1)
    if (p.tags.containsKey(50721)) {
        for (tag in intArrayOf(50721, 50722, 50778, 50779)) {
            p.tags[tag]?.let { g -> f.t[tag] = TiffIfd.Entry(g.type, g.count, g.data) }
        }
    } else {
        f.set(50721, 10, p.cm[0]).set(50778, 3, 23)
    }
    if (jpeg != null) {
        var k = 2; var h = intArrayOf(2, 2)
        while (k < jpeg.size - 20) {
            val m = jpeg[k + 1].toInt() and 0xFF
            if (m in 0xC0..0xC2) {
                val b11 = jpeg[k + 11].toInt() and 0xFF
                h = intArrayOf(b11 ushr 4, b11 and 15); break
            }
            k += 2 + ((jpeg[k + 2].toInt() and 0xFF) shl 8) + (jpeg[k + 3].toInt() and 0xFF)
        }
        f.set(530, 3, h[0], h[1]).set(531, 3, 1)
    }
    for (tag in intArrayOf(50932, 50936, 50937, 50938, 50939, 50940, 50941, 50942, 50981, 50982, 51107, 51108, 51109, 51110)) {
        p.tags[tag]?.let { g -> f.t[tag] = TiffIfd.Entry(g.type, g.count, g.data) }
    }
    val r = TiffIfd()
    fun numArr(k: String): DoubleArray {
        val arr = i.j.optJSONArray(k) ?: return DoubleArray(0)
        return DoubleArray(arr.length()) { arr.optDouble(it, 0.0) }
    }
    r.set(254, 4, 0).set(256, 4, i.w).set(257, 4, i.h).set(258, 3, 16).set(259, 3, 7)
        .set(262, 3, 32803).set(277, 3, 1).set(284, 3, 1)
        .set(33421, 3, i.period, i.period).set(33422, 1, numArr("cfa"))
        .set(50710, 1, 0, 1, 2).set(50711, 3, 1)
        .set(50713, 3, i.period, i.period).set(50714, 5, numArr("black"))
        .set(50717, 4, i.white).set(50718, 5, 1, 1)
        .set(50719, 5, i.crop[0], i.crop[1]).set(50720, 5, i.crop[2], i.crop[3])
        .set(50829, 4, 0, 0, i.h, i.w).set(322, 4, tile).set(323, 4, tile)
    val e = exifFacts(i)
    i.date?.let { f.set(306, it) }
    val header = layoutTiff(f, jpeg ?: preview.data, Triple(r, tiles, packedRaw.size), e)
    return header + packedRaw
}
