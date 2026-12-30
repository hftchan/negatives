// What the app works out about a photo by itself: which way is up, the film it is on, and an automatic print for the grids.
// None of this counts as an edit. The mini PC works out the same things for synced rolls; what it says wins, because it sees the whole roll.
import SwiftUI

/// What is known about a photo without you. look: how likely each of 0...3 turns to the right is (natural logs); film: which film of the roll; print: Film Lab 2, all automatic
struct Seen: Equatable { var look: [Float]?; var film: Int?; var print: String?
  init() {}
  init(_ v: J) { look = v["look"].array.map { $0.compactMap { $0.number.map(Float.init) } }.flatMap { $0.count == 4 ? $0 : nil }; film = v["film"].int; print = v["auto4"].string ?? v["auto"].string }
  func write(to o: inout Obj) { if let look { o["look"] = .arr(look.map { .num(Double($0)) }) }; if let film { o["film"] = J(film) }; if let print { o["auto"] = .str(print) } }
  /// takes over what `o` knows
  mutating func take(_ o: Seen) -> Bool { let old = self; if let l = o.look { look = l }; if let f = o.film { film = f }; if let p = o.print { print = p }; return self != old } }
/// Did you touch this photo?
enum Mark { case none, adjusted, converted
  var touched: Bool { self != .none } }
/// Photos of one film, in the order they were scanned
struct FilmPart: Identifiable, Equatable { let id: String, title: String, detail: String, names: [String], named: Bool }
enum GridFilter: String, CaseIterable, Identifiable { case all = "All Photos", edited = "Edited", untouched = "Not Edited"; var id: String { rawValue } }

/// The program that sees which way is up. Its weights are read from the app straight out of storage, about 22 MB
final class Upright: @unchecked Sendable { static let shared = Upright(); private let data: Data?, net: OpaquePointer?
  private init() { data = Bundle.main.url(forResource: "orient", withExtension: "bin").flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) }
    // mapped data keeps its place for as long as the app runs
    net = data?.withUnsafeBytes { no_open($0.baseAddress!, $0.count) } }
  var works: Bool { net != nil }
  func look(_ p: Pixels) -> [Float]? { guard let net else { return nil }; var l = [Float](repeating: 0, count: 4); let ok = p.a.withUnsafeBytes { no_look(net, $0.bindMemory(to: UInt8.self).baseAddress!, Int32(p.w), Int32(p.h), Int32(p.a.count / (p.w * p.h)), &l) }; return ok != 0 ? l : nil } }

extension Pixels {
  /// a negative as a clear positive, and where the picture is inside the film's edges
  func positive() -> (Pixels, [Double]) { var o = a, b = [Float](repeating: 0, count: 4); let n = Int32(a.count / (w * h))
    o.withUnsafeMutableBytes { let p = $0.bindMemory(to: UInt8.self).baseAddress!; no_positive(p, Int32(w), Int32(h), n, p, &b) }
    return (Pixels(w: w, h: h, a: o), b.map(Double.init)) }
  func cut(_ b: [Double]) -> Pixels { let n = a.count / (w * h), x0 = min(w - 1, Int(b[0] * Double(w))), y0 = min(h - 1, Int(b[1] * Double(h))), cw = max(1, min(w, Int((b[2] * Double(w)).rounded())) - x0), ch = max(1, min(h, Int((b[3] * Double(h)).rounded())) - y0)
    if cw == w, ch == h { return self }; var o = Data(capacity: cw * ch * n); for y in 0..<ch { let s = a.startIndex + ((y0 + y) * w + x0) * n; o.append(a[s..<s + cw * n]) }; return Pixels(w: cw, h: ch, a: o) } }

extension Photo {
  /// light or colour of your own. Until then the grids show the automatic print
  var own: Bool { touch & 1 != 0 || filmLab != nil }
  var mark: Mark { done ? .converted : touch != 0 || filmLab != nil || framing != Framing() || !versions.isEmpty || roll.turned.contains(name) ? .adjusted : .none }
  /// looks again at what you changed; cheap enough for every slider step
  func judge() { let t = shot == nil ? snap.map { no_touched($0, 0, 0) } ?? 0 : no_touched(J.obj(s).lua, shot!.wb[0], shot!.wb[1]); if t != touch { touch = t } } }

/// the automatic picture of a photo nobody has edited: neg: the plain negative
func automatic(_ pic: Pic, _ plain: Plan, _ p: Profile, _ neutral: [Double], print: String?, crop: [Double], edge: [Double]? = nil) -> Pixels {
  let whole = [0.0, 0, 1, 1], (rough, inside) = render(pic, plain, whole, size: nil, space: .sRGB, stride: 4).positive()
  var b = crop == whole ? inside : crop
  // edge: where the film edge was measured. It also cuts off sprocket holes
  if crop == whole, let e = edge, case let c = [max(b[0], e[0]), max(b[1], e[1]), min(b[2], e[2]), min(b[3], e[3])], c[2] - c[0] > (b[2] - b[0]) / 2, c[3] - c[1] > (b[3] - b[1]) / 2 { b = c }
  guard let q = print.flatMap(FilmPrint.init(text:)) else { return rough.cut(b) }
  var s = FULL; q.write(to: &s); return render(pic, Plan(p, neutral, s, nil), b, size: nil, space: .sRGB, stride: 4) }

extension Model {
  // MARK: which way is up
  /// Every photo you did not turn or edit gets the direction that fits it and its neighbours. Turning one yourself teaches the ones next to it.
  func upright(_ r: Roll, force: Set<String> = []) {
    let names = r.order; guard names.contains(where: { r.seen[$0]?.look != nil }) else { return }
    let at = Dictionary(r.photos.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    var logs = [Float](), hand = [UInt8](), rot = [UInt8](repeating: 0, count: names.count)
    for n in names { logs += r.seen[n]?.look ?? [0, 0, 0, 0]; hand.append(r.turned.contains(n) && !force.contains(n) ? UInt8((at[n]?.rot ?? r.saved[n]?.rot ?? 0) & 3) : 255) }
    guard no_roll(Int32(names.count), logs, hand, &rot, nil) != 0 else { return }
    var moved = false
    for (i, n) in names.enumerated() where r.seen[n]?.look != nil && hand[i] == 255 { let to = Int(rot[i]), forced = force.contains(n)
      if let p = at[n] { guard forced || !(p.mark.touched || hasPendingEdit(p)) else { continue }
        if forced { r.turned.remove(n) }
        guard p.rot != to else { if forced { keep(p) }; continue }
        p.rot = to; moved = true; if let e = p.eid { engine.rotate(e, to) }
        if forced { keep(p) } else { r.saved[n]?.rot = to }
        redraw(p); if current === p { NotificationCenter.default.post(name: .redraw, object: p) }
      } else if r.saved[n]?.rot != to, !ghostMark(r, n).touched { r.saved[n]?.rot = to; moved = true } }
    if moved { r.turns &+= 1; writeLocalMetadata(r) } }
  /// you asked for it: also photos you edited or turned before
  func autoRotate(_ l: [Photo]) { guard let r = l.first?.roll else { return }; let known = l.filter { r.seen[$0.name]?.look != nil }; if known.isEmpty { say("Still looking at these photos. Try again in a moment."); study(r); return }; upright(r, force: Set(known.map(\.name))); say(known.count == 1 ? "Turned upright" : "\(known.count) photos checked") }

  // MARK: edited or not, for photos that are still on the mini PC
  func ghostMark(_ r: Roll, _ n: String) -> Mark { guard let v = r.saved[n] else { return .none }
    if let c = r.marks[n], c.at == v.updatedAt { return c.mark == .none && r.turned.contains(n) ? .adjusted : c.mark }
    let m: Mark = v.snap.map(Model.converted) == true ? .converted : v.filmLab != nil || !v.versions.isEmpty || v.framing != Framing() || (v.snap.map { no_touched($0, 0, 0) } ?? 0) != 0 ? .adjusted : .none
    r.marks[n] = (v.updatedAt, m); return m == .none && r.turned.contains(n) ? .adjusted : m }

  // MARK: the films in a roll
  /// one grid, split where the film changes. filmNames: your own names, by the first photo ("-": no film starts here)
  func sortFilms(_ r: Roll) { let names = r.order, at = Dictionary(r.photos.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }); if r.here != at { r.here = at }
    var out = [Int32](repeating: 0, count: names.count); let n = names.isEmpty ? 0 : no_films(Int32(names.count), names.map { Int32(r.seen[$0]?.film ?? -1) }, names.map { k in r.filmNames[k].map { $0 == "-" ? 2 : 1 } ?? 0 }, &out)
    var parts: [FilmPart] = []
    for k in 0..<Int(n) { let l = names.indices.filter { out[$0] == Int32(k) }.map { names[$0] }; guard let first = l.first else { continue }
      let own = r.filmNames[first].flatMap { $0.isEmpty || $0 == "-" ? nil : $0 }
      parts.append(FilmPart(id: first, title: own ?? "Roll \(k + 1)", detail: [FilmPart.kind(l.compactMap { r.seen[$0]?.print }), "\(l.count) photo" + (l.count == 1 ? "" : "s")].compactMap { $0 }.joined(separator: " · "), names: l, named: own != nil)) }
    if parts != r.films { r.films = parts } }
  private func setFilm(_ r: Roll, _ id: String, _ t: String?) { r.filmNames[id] = t; r.filmNamesAt = max(r.filmNamesAt + 1, Model.stamp); r.updatedAt = max(r.updatedAt, r.filmNamesAt); sortFilms(r); writeLocalMetadata(r); pushRollToServer(r) }
  func nameFilm(_ r: Roll, _ id: String, _ t: String) { let t = String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)); setFilm(r, id, t == "-" ? "" : t) }
  func startFilm(_ r: Roll, at name: String) { setFilm(r, name, "") }
  func joinFilm(_ r: Roll, _ id: String) { setFilm(r, id, "-") }

  // MARK: working it out on this device
  /// For photos the mini PC has said nothing about yet: the films first, which is quick, then which way is up
  func study(_ r: Roll) { if r.studying { r.studyAgain = true; return }; guard !r.gone, !isBackground, phase == .ready else { return }
    let all = r.photos.filter { $0.eid != nil && $0.shot?.thumb != nil }, plain = all.contains { r.seen[$0.name]?.print == nil }, blind = Upright.shared.works ? all.filter { r.seen[$0.name]?.look == nil } : []
    // the edges of the film are cut off the automatic pictures, so they are measured here also when the mini PC sent the print
    let open = all.filter { !$0.own && box($0.s) == [0, 0, 1, 1] }, eng: Engine = engine
    guard plain || !blind.isEmpty || !open.isEmpty else { return }; r.studying = true
    Task { @MainActor in defer { r.studying = false; if !r.gone { sortFilms(r); writeLocalMetadata(r) }; if r.studyAgain { r.studyAgain = false; study(r) } /* photos that came while it was busy */ }
      let files = open.map(\.src.cache), missing = Set(await Task.detached(priority: .utility) { files.filter { eng.filmEdge($0) == nil } }.value), bare = open.filter { missing.contains($0.src.cache) }
      if !plain { for p in bare { guard !r.gone, !isBackground, let id = p.eid else { break }; if (try? await engine.scanFilm(id)) != nil, !p.own { redraw(p) } } }
      if plain { var scans: [(NFScan, Int32)] = [], times: [Double] = [], from: [Photo] = []
        for p in all { guard !r.gone, !isBackground, let id = p.eid else { break }; if let s = try? await engine.scanFilm(id) { scans.append(s); times.append(await engine.scanTime(id)); from.append(p); if missing.contains(p.src.cache), !p.own, r.seen[p.name]?.print != nil { redraw(p) } } }
        let input = scans, when = times, library = input.count <= 6 ? rolls.flatMap { r in r.saved.values.compactMap { $0.filmLab?.print } + r.seen.values.compactMap(\.print) } : []
        if !input.isEmpty { let f = await Task.detached(priority: .utility) { filmPrints(input, times: when, known: FilmPrint.films(library)) }.value; guard !r.gone else { return }
          // where the mini PC already numbered some of these photos, the others join the same film
          var number: [Int: Int] = [:]; for (p, k) in zip(from, f.rolls) { if number[k] == nil, let n = r.seen[p.name]?.film { number[k] = n } }
          var next = (r.seen.values.compactMap(\.film).max() ?? -1) + 1; for k in Set(f.rolls).sorted() where number[k] == nil { number[k] = next; next += 1 }
          for ((p, q), k) in zip(zip(from, f.prints), f.rolls) where r.seen[p.name]?.print == nil { var s = r.seen[p.name] ?? Seen(); s.print = q.text; if s.film == nil { s.film = number[k] }; r.seen[p.name] = s; if !p.own { redraw(p) } }
          sortFilms(r) } }
      var n = 0
      for p in blind { guard !r.gone, !isBackground, let h = p.shot, let pic = h.thumb else { break }; if editingFilm { try? await Task.sleep(nanoseconds: 500_000_000) }
        let l = await Task.detached(priority: .utility) { () -> [Float]? in let s = Plan(h.profile, h.neutral, FULL, nil); return Upright.shared.look(render(pic, s, [0, 0, 1, 1], size: nil, space: .sRGB, stride: 4).positive().0) }.value
        guard let l, !r.gone else { continue }; if r.seen[p.name]?.look == nil { r.seen[p.name, default: Seen()].look = l }; n += 1; if n % 12 == 0 { upright(r) } }
      if !r.gone { upright(r) } } }
}
extension Roll {
  var filmObj: Obj { var o = Obj(); for k in filmNames.keys.sorted() { o[k] = .str(filmNames[k]!) }; return o }
  /// your names for the films; the newest ones win
  @discardableResult func takeFilmNames(_ j: J) -> Bool { let at = Int64(j["filmsUpdatedAt"].number ?? 0); guard at > filmNamesAt, let o = j["films"].object else { return false }; filmNamesAt = at; filmNames = [:]; for k in o.keys { if let t = o[k]?.string { filmNames[k] = t } }; return true } }
extension FilmPart {
  /// what most of these photos say their film is
  static func kind(_ prints: [String]) -> String? { let q = prints.compactMap(FilmPrint.init(text:)); guard !q.isEmpty else { return nil }; if q.filter(\.bw).count * 2 > q.count { return "Black and white" }
    let m = q.filter { !$0.bw }.reduce(into: [Int: Int]()) { $0[Int($1.v[12]) % 3, default: 0] += 1 }.max { $0.value < $1.value }?.key ?? 0; return ["Colour film", "Likely Kodak family", "Likely Fujifilm family"][m] } }

/// small sign on a photo you changed: a tick for converted, sliders for anything else. Nothing on a photo you did not touch
struct MarkBadge: View { let mark: Mark
  static func words(_ m: Mark) -> String { [.none: ", not edited", .adjusted: ", edited", .converted: ", converted"][m]! }
  var body: some View { switch mark { case .none: EmptyView()
    case .converted: Image(systemName: "checkmark").font(.system(size: 9, weight: .black)).foregroundStyle(.black).padding(4).background(.film, in: Circle()).padding(6)
    case .adjusted: Image(systemName: "slider.horizontal.3").font(.system(size: 9, weight: .bold)).foregroundStyle(.film).padding(4).background(.black.opacity(0.6), in: Circle()).padding(6) } } }
