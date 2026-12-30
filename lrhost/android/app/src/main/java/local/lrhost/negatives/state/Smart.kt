package local.lrhost.negatives.state

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import local.lrhost.negatives.engine.*
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.min

// What the app works out about a photo by itself: which way is up, the film it is on, and an automatic print for the grids.
// None of this counts as an edit. The mini PC works out the same things for synced rolls; what it says wins, because it sees the whole roll.
// The same rules as native/app/Smart.swift; the thinking itself is native/c/orient.c and film.c.

/** What is known about a photo without you. look: how likely each of 0…3 turns to the right is (natural logs); film: which film of the roll; print: Film Lab 2, all automatic. */
data class Seen(val look: List<Float>? = null, val film: Int? = null, val print: String? = null) {
    /** With everything [o] knows on top. */
    fun with(o: Seen) = Seen(o.look ?: look, o.film ?: film, o.print ?: print)

    fun write(to: JSONObject) {
        if (look != null) to.put("look", JSONArray().apply { look.forEach { put(it.toDouble()) } })
        if (film != null) to.put("film", film)
        if (print != null) to.put("auto", print)
    }

    companion object {
        fun of(v: JSONObject) = Seen(
            v.optJSONArray("look")?.let { a -> List(a.length()) { a.optDouble(it).toFloat() } }?.takeIf { it.size == 4 && it.all(Float::isFinite) },
            (v.opt("film") as? Number)?.toInt(),
            ((v.opt("auto4") as? String) ?: (v.opt("auto") as? String))?.takeIf { it.isNotEmpty() }
        )
    }
}

/** Did you touch this photo? */
enum class Mark(val words: String) {
    NONE(", not edited"), ADJUSTED(", edited"), CONVERTED(", converted");
    val touched: Boolean get() = this != NONE
}

/** Photos of one film, in the order they were scanned. */
data class FilmPart(val id: String, val title: String, val detail: String, val names: List<String>, val named: Boolean) {
    companion object {
        /** What most of these photos say their film is. */
        fun kind(prints: List<String>): String? {
            val q = prints.mapNotNull { FilmPrint.parse(it) }
            if (q.isEmpty()) return null
            if (q.count { it.bw } * 2 > q.size) return "Black and white"
            val m = q.filter { !it.bw }.groupingBy { it.maker }.eachCount().maxByOrNull { it.value }?.key ?: 0
            return listOf("Colour film", "Likely Kodak family", "Likely Fujifilm family")[m]
        }
    }
}

enum class GridFilter(val label: String) { ALL("All Photos"), EDITED("Edited"), UNTOUCHED("Not Edited") }

private val WHOLE = doubleArrayOf(0.0, 0.0, 1.0, 1.0)

/** A negative as a clear positive, and where the picture is inside the film's edges. */
private fun positive(px: Pixels): DoubleArray =
    NativeBridge.nativePositive(px.data, px.w, px.h)?.let { b -> DoubleArray(4) { b[it].toDouble() } } ?: WHOLE

private fun Pixels.cut(b: DoubleArray): Pixels {
    val x0 = min(w - 1, (b[0] * w).toInt()); val y0 = min(h - 1, (b[1] * h).toInt())
    val cw = max(1, min(w, Math.round(b[2] * w).toInt()) - x0); val ch = max(1, min(h, Math.round(b[3] * h).toInt()) - y0)
    if (cw == w && ch == h) return this
    val out = ByteArray(cw * ch * 4)
    for (y in 0 until ch) System.arraycopy(data, ((y0 + y) * w + x0) * 4, out, y * cw * 4, cw * 4)
    return Pixels(cw, ch, out)
}

/**
 * The automatic picture of a photo nobody has edited. plain: the plan of the plain negative.
 * edge: where the film edge was measured; it also cuts off sprocket holes.
 */
internal fun automaticPicture(pic: Pic, plain: DevelopPlan, shot: LoadedShot, print: String?, crop: DoubleArray, edge: DoubleArray?): Pixels {
    val rough = renderPic(pic, plain, WHOLE, null, ColorSpaceMode.SRGB, stride = 4)
    val inside = positive(rough)
    var b = if (crop.contentEquals(WHOLE)) inside else crop
    if (crop.contentEquals(WHOLE) && edge != null) {
        val c = doubleArrayOf(max(b[0], edge[0]), max(b[1], edge[1]), min(b[2], edge[2]), min(b[3], edge[3]))
        if (c[2] - c[0] > (b[2] - b[0]) / 2 && c[3] - c[1] > (b[3] - b[1]) / 2) b = c
    }
    val q = FilmPrint.parse(print) ?: return rough.cut(b)
    val s = JSONObject().put("CropLeft", 0.0).put("CropTop", 0.0).put("CropRight", 1.0).put("CropBottom", 1.0)
    q.write(s)
    return renderPic(pic, DevelopPlan(shot.profile, shot.neutral, s, null), b, null, ColorSpaceMode.SRGB, stride = 4)
}

// ---- Which way is up ----

/** Every photo you did not turn or edit gets the direction that fits it and its neighbours. Turning one yourself teaches the ones next to it. */
fun NegativesAppState.upright(r: RollModel, force: Set<String> = emptySet()) {
    val names = r.order
    if (names.none { r.seen[it]?.look != null }) return
    val at = r.photos.associateBy { it.name }
    val logs = FloatArray(4 * names.size); val hand = ByteArray(names.size)
    for ((i, n) in names.withIndex()) {
        r.seen[n]?.look?.forEachIndexed { k, x -> logs[4 * i + k] = x }
        hand[i] = if (r.turned.containsKey(n) && n !in force) ((at[n]?.rot ?: r.saved[n]?.rot ?: 0) and 3).toByte() else -1
    }
    val rot = NativeBridge.nativeOrientRoll(logs, hand) ?: return
    var moved = false
    for ((i, n) in names.withIndex()) {
        if (r.seen[n]?.look == null || hand[i] != (-1).toByte()) continue
        val to = rot[i].toInt() and 3; val forced = n in force
        val p = at[n]; val s = r.saved[n]
        if (p != null) {
            if (!forced && (p.mark.touched || hasPendingEdit(p))) continue
            if (forced) r.turned.remove(n)
            if (p.rot == to) { if (forced) keepPhoto(p); continue }
            p.rot = to; moved = true
            p.eid?.let { engine?.rotate(it, to) }
            if (forced) keepPhoto(p) else if (s != null) r.saved[n] = s.copy(rot = to)
            redrawThumb(p)
            if (currentPhoto === p) gpuRedrawTick++
        } else if (s != null && s.rot != to && !ghostMark(r, n).touched) {
            r.saved[n] = s.copy(rot = to); moved = true
        }
    }
    if (moved) { r.turns++; writeLocalMetadata(r) }
}

/** You asked for it: also photos you edited or turned before. */
fun NegativesAppState.autoRotate(list: List<PhotoModel>) {
    val r = list.firstOrNull()?.roll ?: return
    val known = list.filter { r.seen[it.name]?.look != null }
    if (known.isEmpty()) { say("Still looking at these photos. Try again in a moment."); study(r); return }
    upright(r, known.mapTo(HashSet()) { it.name })
    say(if (known.size == 1) "Turned upright" else "${known.size} photos checked")
}

// ---- Edited or not, for photos that are still on the mini PC ----
fun NegativesAppState.ghostMark(r: RollModel, n: String): Mark {
    val v = r.saved[n] ?: return Mark.NONE
    val m = r.marks[n]?.takeIf { it.first == v.updatedAt }?.second ?: when {
        v.snap?.let(::isConvertedSnap) == true -> Mark.CONVERTED
        v.filmLab != null || v.versions.isNotEmpty() || v.framing != Framing() || (v.snap?.let { NativeBridge.nativeTouched(it, 0.0, 0.0) } ?: 0) != 0 -> Mark.ADJUSTED
        else -> Mark.NONE
    }.also { r.marks[n] = Pair(v.updatedAt, it) }
    return if (m == Mark.NONE && r.turned.containsKey(n)) Mark.ADJUSTED else m
}

// ---- The films in a roll ----

/** One grid, split where the film changes. filmNames: your own names, by the first photo ("-": no film starts here). */
fun NegativesAppState.sortFilms(r: RollModel) {
    val names = r.order
    val at = r.photos.associateBy { it.name }
    if (r.here != at) r.here = at
    val part = if (names.isEmpty()) IntArray(0) else NativeBridge.nativeFilmParts(
        IntArray(names.size) { r.seen[names[it]]?.film ?: -1 },
        ByteArray(names.size) { i -> when (r.filmNames[names[i]]) { null -> 0; "-" -> 2; else -> 1 } }
    ) ?: IntArray(names.size)
    val parts = names.indices.groupBy({ part[it] }, { names[it] }).toSortedMap().map { (k, l) ->
        val own = r.filmNames[l.first()]?.takeIf { it.isNotEmpty() && it != "-" }
        val kind = FilmPart.kind(l.mapNotNull { r.seen[it]?.print })
        FilmPart(l.first(), own ?: "Roll ${k + 1}", listOfNotNull(kind, "${l.size} photo" + if (l.size == 1) "" else "s").joinToString(" · "), l, own != null)
    }
    if (parts != r.films) r.films = parts
}

private fun NegativesAppState.setFilm(r: RollModel, id: String, name: String) {
    r.filmNames[id] = name
    r.filmNamesAt = max(r.filmNamesAt + 1L, System.currentTimeMillis())
    r.updatedAt = max(r.updatedAt, r.filmNamesAt)
    sortFilms(r); writeLocalMetadata(r); pushRollToServer(r)
}
fun NegativesAppState.nameFilm(r: RollModel, id: String, name: String) { val t = name.trim().take(60); setFilm(r, id, if (t == "-") "" else t) }
fun NegativesAppState.startFilm(r: RollModel, at: String) = setFilm(r, at, "")
fun NegativesAppState.joinFilm(r: RollModel, id: String) = setFilm(r, id, "-")

// ---- Working it out on this device ----

/** For photos the mini PC has said nothing about yet: the films first, which is quick, then which way is up. */
fun NegativesAppState.study(r: RollModel) {
    val eng = engine ?: return
    if (r.studying) { r.studyAgain = true; return }
    if (r.gone || phase != AppPhase.Ready) return
    val all = r.photos.filter { it.eid != null && it.shot?.thumb != null }.sortedWith { a, b -> compareNames(a.name, b.name) }
    if (all.isEmpty()) return
    r.studying = true
    scope.launch {
        try {
            // the edges of the film are cut off the automatic pictures, so they are measured here also when the mini PC sent the print
            val open = all.filter { !it.own && it.crop.contentEquals(WHOLE) }
            val bare = withContext(Dispatchers.IO) { open.filter { eng.filmEdge(it.src.cache) == null } }.toHashSet()
            val plain = all.any { r.seen[it.name]?.print == null }
            val scans = ArrayList<ByteArray>(); val cameras = ArrayList<Int>(); val times = ArrayList<Double>(); val from = ArrayList<PhotoModel>()
            for (p in if (plain) all else all.filter { it in bare }) {
                if (r.gone) return@launch
                val id = p.eid ?: continue
                try {
                    val s = eng.scanFilm(id); val t = eng.scanTime(id)
                    scans.add(s.first); cameras.add(s.second); times.add(t); from.add(p)
                    if (p in bare && !p.own && r.seen[p.name]?.print != null) redrawThumb(p)
                } catch (e: CancellationException) { throw e } catch (_: Throwable) { /* this one stays a plain positive */ }
            }
            if (plain && scans.isNotEmpty()) {
                val library = if (scans.size <= 6) rolls.flatMap { q -> q.saved.values.mapNotNull { it.filmLab?.print } + q.seen.values.mapNotNull { it.print } } else emptyList()
                val (prints, found) = withContext(Dispatchers.Default) { FilmPrint.learnRolls(scans, cameras, FilmPrint.films(library), times) }
                if (r.gone) return@launch
                // where the mini PC already numbered some of these photos, the others join the same film
                val number = HashMap<Int, Int>()
                for ((i, p) in from.withIndex()) r.seen[p.name]?.film?.let { number.putIfAbsent(found[i], it) }
                var next = (r.seen.values.mapNotNull { it.film }.maxOrNull() ?: -1) + 1
                for (k in found.toSortedSet()) if (k !in number) number[k] = next++
                for ((i, p) in from.withIndex()) {
                    val s = r.seen[p.name] ?: Seen()
                    if (s.print != null) continue
                    r.seen[p.name] = s.copy(print = prints[i].text, film = s.film ?: number[found[i]])
                    if (!p.own) redrawThumb(p)
                }
                sortFilms(r)
            }
            val blind = all.filter { r.seen[it.name]?.look == null }
            if (blind.isEmpty() || !withContext(Dispatchers.IO) { orientNet != 0L }) return@launch
            var n = 0
            for (p in blind) {
                if (r.gone) return@launch
                val h = p.shot ?: continue; val pic = h.thumb ?: continue
                while (editingFilm) delay(500)
                val look = withContext(Dispatchers.Default) {
                    runCatching {
                        val px = renderPic(pic, DevelopPlan(h.profile, h.neutral, JSONObject(), null), WHOLE, null, ColorSpaceMode.SRGB, stride = 4)
                        positive(px)
                        NativeBridge.nativeOrientLook(orientNet, px.data, px.w, px.h)?.toList()
                    }.getOrNull()
                } ?: continue
                val s = r.seen[p.name] ?: Seen()
                if (s.look == null) r.seen[p.name] = s.copy(look = look)
                if (++n % 12 == 0) upright(r)
            }
            upright(r)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            android.util.Log.w("Negatives", "study", e)
        } finally {
            r.studying = false
            if (!r.gone) { sortFilms(r); writeLocalMetadata(r) }
            // photos that came while it was busy
            if (r.studyAgain) { r.studyAgain = false; study(r) }
        }
    }
}

/** Your names for the films; the newest ones win. */
fun RollModel.takeFilmNames(j: JSONObject): Boolean {
    val at = j.optLong("filmsUpdatedAt", 0L)
    val o = j.optJSONObject("films") ?: return false
    if (at <= filmNamesAt) return false
    filmNamesAt = at
    filmNames.clear()
    for (k in o.keys()) (o.opt(k) as? String)?.let { filmNames[k] = it }
    return true
}

fun RollModel.filmNamesJson(): JSONObject = JSONObject().apply { for ((k, v) in filmNames.toSortedMap()) put(k, v) }
