package local.lrhost.negatives.engine

import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

data class ParsedCmd(val args: List<String>, val out: String?, val err: String?)

fun parseShellCommand(s: String): ParsedCmd {
    val c = s.toByteArray(Charsets.UTF_8)
    val words = ArrayList<String>()
    var out: String? = null
    var err: String? = null
    var i = 0; var to = 0
    fun sp(b: Int) = b == 32 || b in 9..13
    while (i < c.size) {
        val ch = c[i].toInt() and 0xFF
        if (sp(ch)) { i++; continue }
        if (ch == 62 || (ch == 50 && i + 1 < c.size && (c[i + 1].toInt() and 0xFF) == 62)) {
            to = if (ch == 62) 1 else 2; i += to; continue
        }
        val t = ArrayList<Byte>()
        while (i < c.size) {
            val b = c[i].toInt() and 0xFF
            if (sp(b) || b == 62) break
            when (b) {
                39 -> { i++; while (i < c.size && (c[i].toInt() and 0xFF) != 39) { t.add(c[i]); i++ }; i++ }
                34 -> {
                    i++
                    while (i < c.size && (c[i].toInt() and 0xFF) != 34) {
                        if ((c[i].toInt() and 0xFF) == 92 && i + 1 < c.size) {
                            val nx = c[i + 1].toInt() and 0xFF
                            if (nx == 34 || nx == 92 || nx == 36 || nx == 96) i++
                        }
                        t.add(c[i]); i++
                    }
                    i++
                }
                92 -> { if (i + 1 < c.size) t.add(c[i + 1]); i += 2 }
                else -> { t.add(c[i]); i++ }
            }
        }
        val v = String(t.toByteArray(), Charsets.UTF_8)
        when (to) { 1 -> out = v; 2 -> err = v; else -> words.add(v) }
        to = 0
    }
    return ParsedCmd(words, out, err)
}

/** Split Negative Lab Pro's multi-branch mpr: ImageMagick command into parallel sub-commands across CPU cores. */
fun splitMagickMpr(a: List<String>): List<List<String>>? {
    val w = a.indices.firstOrNull { a[it] == "-write" && it + 2 < a.size && a[it + 1].startsWith("mpr:") && a[it + 2] == "+delete" } ?: return null
    val x = a[w + 1]
    val head = a.subList(0, w + 3)
    if (head.contains("(")) return null
    val parts = ArrayList<List<String>>()
    var i = w + 3
    while (i + 1 < a.size && a[i] == "(" && a[i + 1] == x) {
        var d = 0; var j = i
        do {
            if (a[j] == "(") d++ else if (a[j] == ")") d--
            j++
        } while (d > 0 && j < a.size)
        val g = a.subList(i, j)
        if (d > 0 || g.size < 4 || g.takeLast(4) != listOf("-write", "info:", "+delete", ")") ||
            g.count { it.startsWith("mpr:") } != 1 || g.count { it == "-write" } != 1
        ) break
        parts.add(head + g + listOf("null:"))
        i = j
    }
    val rest = a.subList(i, a.size)
    if (parts.size < 2 || rest.isEmpty() || rest.any { it.startsWith("mpr:") && it != x }) return null
    return parts + listOf(head + rest)
}

class MagickRunner(lanes: Int, private val tmpDir: String) {
    private val pool = Executors.newFixedThreadPool(lanes.coerceIn(2, 6))
    private val seq = AtomicInteger(0)

    init {
        File(tmpDir).mkdirs()
        if (NativeBridge.loaded) NativeBridge.nativeMagickStart()
    }

    fun run(args: List<String>, done: (Int, String, String) -> Unit) {
        val parts = splitMagickMpr(args) ?: listOf(args)
        val lock = Any()
        var remaining = parts.size
        var finalCode = 0
        val outs = Array(parts.size) { "" }
        val errs = ArrayList<String>()

        parts.forEachIndexed { k, part ->
            pool.execute {
                val id = seq.incrementAndGet()
                val textFiles = ArrayList<String>()
                val mprKeys = HashSet<String>()
                val mapped = part.mapIndexed { idx, tok ->
                    when {
                        tok.startsWith("mpr:") -> {
                            val key = "${tok.drop(4)}_$id"
                            mprKeys.add(key)
                            "mpr:$key"
                        }
                        tok == "info:" || tok == "info:-" || tok == "txt:" || tok == "txt:-" -> {
                            val f = "$tmpDir/i$id.$idx"
                            textFiles.add(f)
                            tok.take(4) + ":" + f
                        }
                        tok.startsWith("/") -> NativeBridge.nativeReal(tok) ?: tok
                        else -> tok
                    }
                }
                val argv = (listOf("magick") + mapped).toTypedArray()
                val res = NativeBridge.nativeMagickRun(argv)
                val code = (res.getOrNull(0) as? Int) ?: 1
                val errStr = (res.getOrNull(1) as? String) ?: ""
                for (key in mprKeys) NativeBridge.nativeMagickForget(key)
                val text = textFiles.joinToString("") { path ->
                    val f = File(path)
                    val s = if (f.exists()) runCatching { f.readText() }.getOrDefault("") else ""
                    f.delete()
                    s
                }
                val finished: Triple<Int, String, String>? = synchronized(lock) {
                    outs[k] = text
                    if (code != 0) finalCode = code
                    if (errStr.isNotEmpty()) errs.add(errStr)
                    remaining--
                    if (remaining == 0) Triple(finalCode, outs.joinToString(""), errs.joinToString("\n")) else null
                }
                if (finished != null) done(finished.first, finished.second, finished.third)
            }
        }
    }
}
