package local.lrhost.negatives.engine

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.ColorSpace
import android.graphics.Gainmap
import android.graphics.Matrix
import android.graphics.Paint
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import androidx.documentfile.provider.DocumentFile
import androidx.exifinterface.media.ExifInterface
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import kotlin.math.max
import kotlin.math.min

/**
 * Full-resolution export encoder for Android 17 + Pixel 6 Pro:
 * - Android Ultra HDR JPEG (ISO 21496-1 Gainmap on API 34+ -> true HDR highlights on Pixel OLED & Google Photos!)
 * - Standard JPEG, WebP (lossy/lossless), PNG, 8/16-bit TIFF (LZW via libtiff), 8/16-bit JPEG XL (libjxl), Lightroom DNG
 * - Preserves full EXIF + colour space (Display P3 / sRGB / Adobe RGB / ProPhoto RGB) + Framing (straighten & stretch)
 */
object Exporter {

    // ALPHA_8 can have padding after each row. Only allocate when needed.
    internal fun gainMapRows(data: ByteArray, width: Int, height: Int, stride: Int): ByteBuffer {
        require(width > 0 && height > 0 && stride >= width && stride <= Int.MAX_VALUE / height)
        require(data.size == width * height)
        if (width == stride) return ByteBuffer.wrap(data)
        val padded = ByteArray(stride * height)
        for (row in 0 until height) data.copyInto(padded, row * stride, row * width, (row + 1) * width)
        return ByteBuffer.wrap(padded)
    }

    private fun androidColorSpace(space: ColorSpaceMode): ColorSpace = when (space) {
        ColorSpaceMode.SRGB -> ColorSpace.get(ColorSpace.Named.SRGB)
        ColorSpaceMode.P3 -> ColorSpace.get(ColorSpace.Named.DISPLAY_P3)
        ColorSpaceMode.ADOBE -> ColorSpace.get(ColorSpace.Named.ADOBE_RGB)
        ColorSpaceMode.PRO_PHOTO -> ColorSpace.get(ColorSpace.Named.PRO_PHOTO_RGB)
    }

    private fun applyFraming(src: Bitmap, framing: Framing): Bitmap {
        if (framing.isIdentity) return src
        val w = src.width; val h = src.height
        val aspect = w.toDouble() / max(1, h).toDouble()
        val m = framing.mapping(aspect)
        // Forward transform = inverse of sampling mapping in pixel coordinates
        val det = m.a * m.d - m.b * m.c
        if (kotlin.math.abs(det) < 1e-9) return src
        val ia = m.d / det; val ib = -m.b / det; val ic = -m.c / det; val id = m.a / det
        val mat = Matrix().apply {
            setValues(floatArrayOf(
                ia.toFloat(), (ib * w / h).toFloat(), (w * 0.5 * (1.0 - ia - ib)).toFloat(),
                (ic * h / w).toFloat(), id.toFloat(), (h * 0.5 * (1.0 - ic - id)).toFloat(),
                0f, 0f, 1f
            ))
        }
        val out = Bitmap.createBitmap(w, h, src.config ?: Bitmap.Config.ARGB_8888, true, src.colorSpace ?: ColorSpace.get(ColorSpace.Named.SRGB))
        val canvas = Canvas(out)
        canvas.drawBitmap(src, mat, Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG))
        if (out !== src) src.recycle()
        return out
    }

    private fun applyFramingAlpha(src: Bitmap, framing: Framing): Bitmap {
        if (framing.isIdentity) return src
        val w = src.width; val h = src.height
        val aspect = w.toDouble() / max(1, h).toDouble()
        val m = framing.mapping(aspect)
        val det = m.a * m.d - m.b * m.c
        if (kotlin.math.abs(det) < 1e-9) return src
        val ia = m.d / det; val ib = -m.b / det; val ic = -m.c / det; val id = m.a / det
        val mat = Matrix().apply {
            setValues(floatArrayOf(
                ia.toFloat(), (ib * w / h).toFloat(), (w * 0.5 * (1.0 - ia - ib)).toFloat(),
                (ic * h / w).toFloat(), id.toFloat(), (h * 0.5 * (1.0 - ic - id)).toFloat(),
                0f, 0f, 1f
            ))
        }
        val out = Bitmap.createBitmap(w, h, Bitmap.Config.ALPHA_8)
        Canvas(out).drawBitmap(src, mat, Paint(Paint.FILTER_BITMAP_FLAG))
        if (out !== src) src.recycle()
        return out
    }

    /** Software bilinear framing warp for 16-bit RGB/RGBA buffers (TIFF & 16-bit JXL). */
    private fun applyFramingRaw(bmp: RawBitmap, framing: Framing): RawBitmap {
        if (framing.isIdentity) return bmp
        val w = bmp.w; val h = bmp.h; val ch = bmp.channels; val bps = bmp.bits / 8
        val m = framing.mapping(w.toDouble() / max(1, h).toDouble())
        val out = ByteArray(bmp.data.size)
        val src = bmp.data
        if (bmp.bits == 16) {
            val sBuf = ByteBuffer.wrap(src).order(java.nio.ByteOrder.LITTLE_ENDIAN).asShortBuffer()
            val dBuf = ByteBuffer.wrap(out).order(java.nio.ByteOrder.LITTLE_ENDIAN).asShortBuffer()
            for (y in 0 until h) {
                val v = (y + 0.5) / h
                for (x in 0 until w) {
                    val u = (x + 0.5) / w
                    val (su, sv) = m.sample(u, v)
                    val sx = (su * w - 0.5).coerceIn(0.0, (w - 1).toDouble())
                    val sy = (sv * h - 0.5).coerceIn(0.0, (h - 1).toDouble())
                    val x0 = sx.toInt(); val y0 = sy.toInt()
                    val x1 = min(w - 1, x0 + 1); val y1 = min(h - 1, y0 + 1)
                    val fx = sx - x0; val fy = sy - y0
                    val o00 = (y0 * w + x0) * ch; val o10 = (y0 * w + x1) * ch
                    val o01 = (y1 * w + x0) * ch; val o11 = (y1 * w + x1) * ch
                    val dst = (y * w + x) * ch
                    for (c in 0 until ch) {
                        val v00 = sBuf.get(o00 + c).toInt() and 0xFFFF
                        val v10 = sBuf.get(o10 + c).toInt() and 0xFFFF
                        val v01 = sBuf.get(o01 + c).toInt() and 0xFFFF
                        val v11 = sBuf.get(o11 + c).toInt() and 0xFFFF
                        val top = v00 + (v10 - v00) * fx
                        val bot = v01 + (v11 - v01) * fx
                        dBuf.put(dst + c, (top + (bot - top) * fy + 0.5).toInt().coerceIn(0, 65535).toShort())
                    }
                }
            }
        } else {
            for (y in 0 until h) {
                val v = (y + 0.5) / h
                for (x in 0 until w) {
                    val u = (x + 0.5) / w
                    val (su, sv) = m.sample(u, v)
                    val sx = (su * w - 0.5).coerceIn(0.0, (w - 1).toDouble())
                    val sy = (sv * h - 0.5).coerceIn(0.0, (h - 1).toDouble())
                    val x0 = sx.toInt(); val y0 = sy.toInt()
                    val x1 = min(w - 1, x0 + 1); val y1 = min(h - 1, y0 + 1)
                    val fx = sx - x0; val fy = sy - y0
                    val o00 = (y0 * w + x0) * ch; val o10 = (y0 * w + x1) * ch
                    val o01 = (y1 * w + x0) * ch; val o11 = (y1 * w + x1) * ch
                    val dst = (y * w + x) * ch
                    for (c in 0 until ch) {
                        val v00 = src[o00 + c].toInt() and 0xFF
                        val v10 = src[o10 + c].toInt() and 0xFF
                        val v01 = src[o01 + c].toInt() and 0xFF
                        val v11 = src[o11 + c].toInt() and 0xFF
                        val top = v00 + (v10 - v00) * fx
                        val bot = v01 + (v11 - v01) * fx
                        out[dst + c] = (top + (bot - top) * fy + 0.5).toInt().coerceIn(0, 255).toByte()
                    }
                }
            }
        }
        return RawBitmap(w, h, bmp.bits, ch, out)
    }

    private fun writeExifToFile(file: File, info: RawInfo) {
        runCatching {
            val ex = ExifInterface(file)
            if (info.make.isNotEmpty()) ex.setAttribute(ExifInterface.TAG_MAKE, info.make)
            if (info.model.isNotEmpty()) ex.setAttribute(ExifInterface.TAG_MODEL, info.model)
            ex.setAttribute(ExifInterface.TAG_SOFTWARE, "Negatives Android")
            if (info.iso > 0) ex.setAttribute(ExifInterface.TAG_PHOTOGRAPHIC_SENSITIVITY, info.iso.toInt().toString())
            if (info.shutter > 0) ex.setAttribute(ExifInterface.TAG_EXPOSURE_TIME, info.shutter.toString())
            if (info.aperture > 0) ex.setAttribute(ExifInterface.TAG_F_NUMBER, info.aperture.toString())
            if (info.focal > 0) ex.setAttribute(ExifInterface.TAG_FOCAL_LENGTH, "${(info.focal * 100).toInt()}/100")
            if (info.lens.isNotEmpty()) ex.setAttribute(ExifInterface.TAG_LENS_MODEL, info.lens)
            info.date?.let {
                ex.setAttribute(ExifInterface.TAG_DATETIME_ORIGINAL, it)
                ex.setAttribute(ExifInterface.TAG_DATETIME, it)
            }
            ex.saveAttributes()
        }
    }

    suspend fun exportToFile(
        engine: NativeEngine,
        photoEid: Int,
        framing: Framing,
        options: ExportOptions,
        outFile: File
    ): Long {
        outFile.parentFile?.mkdirs()
        val best = options.longEdge == 0 || options.longEdge > 2048

        if (options.format == ExportFormat.DNG) {
            val dngBytes = engine.dng(photoEid, merged = !options.mask)
            outFile.writeBytes(dngBytes)
            return dngBytes.size.toLong()
        }

        if (options.format == ExportFormat.ULTRA_HDR && Build.VERSION.SDK_INT >= 34) {
            val uhdr = engine.developUltraHdr(photoEid, options.longEdge.takeIf { it > 0 }, options.space, options.sharpen, best, options.clean)
            val cs = androidColorSpace(options.space)
            var sdrBmp = Bitmap.createBitmap(uhdr.w, uhdr.h, Bitmap.Config.ARGB_8888, true, cs)
            sdrBmp.copyPixelsFromBuffer(ByteBuffer.wrap(uhdr.sdrRgba))
            var gmBmp = Bitmap.createBitmap(uhdr.gmW, uhdr.gmH, Bitmap.Config.ALPHA_8)
            gmBmp.copyPixelsFromBuffer(gainMapRows(uhdr.gainMapAlpha8, uhdr.gmW, uhdr.gmH, gmBmp.rowBytes))
            if (!framing.isIdentity) {
                sdrBmp = applyFraming(sdrBmp, framing)
                gmBmp = applyFramingAlpha(gmBmp, framing)
            }
            val gainmap = Gainmap(gmBmp).apply {
                setRatioMin(1.0f, 1.0f, 1.0f)
                setRatioMax(4.0f, 4.0f, 4.0f) // +2.0 stops of film highlight HDR on Pixel OLED
                setGamma(1.0f, 1.0f, 1.0f)
                setEpsilonSdr(0.015625f, 0.015625f, 0.015625f)
                setEpsilonHdr(0.015625f, 0.015625f, 0.015625f)
                minDisplayRatioForHdrTransition = 1.0f
                displayRatioForFullHdr = 4.0f
            }
            sdrBmp.gainmap = gainmap
            val q = (options.quality * 100).toInt().coerceIn(30, 100)
            FileOutputStream(outFile).use { fos ->
                if (!sdrBmp.compress(Bitmap.CompressFormat.JPEG, q, fos)) error("Ultra HDR JPEG encode failed")
            }
            sdrBmp.recycle()
            gmBmp.recycle()
            if (options.facts) {
                val origBytes = outFile.readBytes()
                writeExifToFile(outFile, uhdr.info)
                // Safety guard: if ExifInterface ever stripped the trailing MPF Ultra HDR Gainmap, restore original!
                if (outFile.length() + 4096 < origBytes.size) outFile.writeBytes(origBytes)
            }
            return outFile.length()
        }

        val bits = options.bits
        val channels = if (options.format == ExportFormat.JXL || options.format == ExportFormat.TIFF) 3 else 4
        val (rawBmp, info) = engine.develop(photoEid, options.longEdge.takeIf { it > 0 }, options.space, bits, channels, options.sharpen, best, options.clean)
        val bmp = if (options.format == ExportFormat.JXL || options.format == ExportFormat.TIFF) applyFramingRaw(rawBmp, framing) else rawBmp

        // without it every other program takes Display P3, Adobe RGB or ProPhoto numbers for sRGB
        val icc = if (options.format == ExportFormat.JXL || options.format == ExportFormat.TIFF) NativeBridge.nativeIcc(options.space.matrixFloat, options.space.curve, options.space.title) else null
        when (options.format) {
            ExportFormat.TIFF -> {
                check(bmp.channels == 3 && icc != null) { "Missing TIFF pixels or colour profile" }
                val temp = File.createTempFile("export-", ".tif", outFile.absoluteFile.parentFile)
                try {
                    ParcelFileDescriptor.open(temp, ParcelFileDescriptor.MODE_READ_WRITE).use { output ->
                        check(NativeBridge.nativeWriteTiff(
                            output.fd, bmp.data, bmp.w, bmp.h, bmp.bits, options.compress,
                            icc, if (options.facts) info.make else "", if (options.facts) info.model else "",
                            if (options.facts) (info.date ?: "") else ""
                        )) { "TIFF encode failed" }
                        output.fileDescriptor.sync()
                    }
                    android.system.Os.rename(temp.path, outFile.path)
                } finally {
                    temp.delete()
                }
            }
            ExportFormat.JXL -> {
                val q100 = options.quality * 100.0
                val dist = if (q100 >= 100.0) 0.1 else if (q100 >= 30.0) 0.1 + (100.0 - q100) * 0.09 else 6.4 + (30.0 - q100) * 0.2
                val ex = if (options.facts) exifBlock(info) else null
                val bytes = NativeBridge.nativeEncodeJxl(
                    bmp.data, bmp.w, bmp.h, bmp.bits, dist.toFloat(), options.lossless,
                    if (options.lossless) 3 else 5, icc, ex
                ) ?: error("JPEG XL encode failed")
                outFile.writeBytes(bytes)
            }
            else -> {
                val cs = androidColorSpace(options.space)
                var bm = Bitmap.createBitmap(bmp.w, bmp.h, Bitmap.Config.ARGB_8888, true, cs)
                bm.copyPixelsFromBuffer(ByteBuffer.wrap(bmp.data))
                if (!framing.isIdentity) bm = applyFraming(bm, framing)
                // Drop unused alpha channel so PNG/WebP/JPEG encoders write compact 3-channel RGB (~25% smaller PNGs)
                bm.setHasAlpha(false)
                val q = (options.quality * 100).toInt().coerceIn(30, 100)
                val cf = when (options.format) {
                    ExportFormat.PNG -> Bitmap.CompressFormat.PNG
                    ExportFormat.WEBP -> if (options.lossless) Bitmap.CompressFormat.WEBP_LOSSLESS else Bitmap.CompressFormat.WEBP_LOSSY
                    else -> Bitmap.CompressFormat.JPEG
                }
                FileOutputStream(outFile).use { fos ->
                    if (!bm.compress(cf, q, fos)) error("${options.format.id} encode failed")
                }
                bm.recycle()
                if (options.facts && (options.format == ExportFormat.JPEG || options.format == ExportFormat.ULTRA_HDR || options.format == ExportFormat.WEBP)) {
                    writeExifToFile(outFile, info)
                }
            }
        }
        return outFile.length()
    }

    /** Save an exported file into the Android Gallery (MediaStore Pictures/Negatives) with zero storage permissions needed! */
    fun saveToGallery(context: Context, file: File, format: ExportFormat): Uri {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.MIME_TYPE, format.mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/Negatives")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val resolver = context.contentResolver
        val collection = if (format == ExportFormat.DNG || format == ExportFormat.JXL || format == ExportFormat.TIFF) {
            MediaStore.Files.getContentUri("external")
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        val uri = resolver.insert(collection, values) ?: error("Could not create Gallery entry")
        try {
            resolver.openOutputStream(uri)?.use { out -> file.inputStream().use { it.copyTo(out) } }
                ?: error("Could not write Gallery file")
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            check(resolver.update(uri, values, null, null) == 1) { "Could not publish Gallery file" }
            return uri
        } catch (e: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            throw e
        }
    }

    /** Save exported files straight into a user-selected SAF folder / USB-C SSD / SD card. */
    fun saveToSafFolder(context: Context, treeUri: Uri, file: File, format: ExportFormat) {
        val dir = DocumentFile.fromTreeUri(context, treeUri) ?: error("Folder unavailable")
        // Request a new document. A repeat export must never delete an earlier
        // edit, especially when the external drive is full or disconnected.
        val doc = dir.createFile(format.mime, file.name) ?: error("Could not create ${file.name}")
        try {
            context.contentResolver.openOutputStream(doc.uri)?.use { out -> file.inputStream().use { it.copyTo(out) } }
                ?: error("Could not write ${file.name}")
        } catch (e: Exception) {
            runCatching { doc.delete() }
            throw e
        }
    }
}
