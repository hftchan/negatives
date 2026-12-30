// Film Lab 2 on this side of the C engine (c/film.c): what one photo's conversion is, how it is stored, and how it becomes a Plan.
// Why it works the way it does: docs/COLOUR-RESEARCH.md
import Foundation

/// One photo's conversion: what was measured from its film, and the sliders. A row of numbers, the same on every device.
struct FilmPrint: Equatable {
  enum Look: Int, CaseIterable, Identifiable { case accurate = 0, kodak, fuji
    var id: Int { rawValue }
    var title: String { ["Accurate", "Kodak paper", "Fuji paper"][rawValue] } }
  /// places in the row; see nf_save in c/film.c. All run from -1 to 1 except exposure (stops) and light (0 to 1)
  enum Slider: Int { case exposure = 15, contrast = 18, highlights, shadows, blacks, warmth, tint, light, shadowWarmth, highlightWarmth, saturation, skies, stone, leaves, lookLess, whites, shadowTint, highlightTint, detail, dust, fringe, chroma, grain
    var normal: Double { self == .light ? 0.75 : 0 } }
  static let key = "NegativesFilm"
  private(set) var v: [Double]
  /// the tools of 4.0: curves, colour mixer, light and detail. Stored apart, so older versions still open the photo
  var tools = PrintTools()
  init(_ p: NFPhoto) { var p = p; v = [Double](repeating: 0, count: Int(NF_VALUES)); nf_save(&p, &v) }
  /// the numbers, and after a bar the tools
  init?(text whole: String) { let part = whole.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false), text = String(part.first ?? ""); tools = PrintTools(text: part.count > 1 ? String(part[1]) : ""); v = text.split(separator: " ").map { Double($0) ?? .nan }; if v.count == Int(NF_FIRST) || v.count == Int(NF_PREVIOUS) { v += [Double](repeating: 0, count: Int(NF_VALUES) - v.count) }; guard v.count == Int(NF_VALUES), photo != nil else { return nil } }
  /// Omit unused trailing sliders in both recipe versions.
  var text: String { let t = tools.text; return t.isEmpty ? numbers : numbers + "|" + t }
  private var numbers: String { let n = v[Int(NF_FIRST)...].allSatisfy { $0 == 0 } ? Int(NF_FIRST) : v[36...].allSatisfy { $0 == 0 } ? 36 : v.count; return v[..<n].map { String(format: "%.6g", $0) }.joined(separator: " ") }
  var photo: NFPhoto? { var p = NFPhoto(); guard nf_load(v, Int32(v.count), &p) != 0 else { return nil }; _ = nf_tools(&p.tools, tools.text); return p }
  /// One print of every film that was learned from a whole roll (eight photos or more), out of all the prints in the library
  static func films(_ prints: [String]) -> [FilmPrint] { var seen: [[Double]: (n: Int, print: FilmPrint)] = [:]
    for q in prints.compactMap(FilmPrint.init(text:)) where !q.bw { seen[Array(q.v[4...9]), default: (0, q)].n += 1 }
    return seen.values.filter { $0.n >= 8 }.map(\.print) }
  subscript(_ s: Slider) -> Double { get { v[s.rawValue] } set {
    // Shadows, Whites and Blacks of 4.0 leave the darks and lights their steps. An edit that already used the older ones keeps its look
    if [.shadows, .whites, .blacks].contains(s), !old, tools.tone < 2, newValue != 0, self[.shadows] == 0, self[.whites] == 0, self[.blacks] == 0 { tools.tone = 2 }
    v[s.rawValue] = newValue } }
  /// uses the tone sliders from before 4.0, which cut off the darks and flattened the lights
  var oldTone: Bool { !old && tools.tone < 2 && (self[.shadows] != 0 || self[.whites] != 0 || self[.blacks] != 0) }
  var look: Look { get { Look(rawValue: Int(v[13])) ?? .accurate } set { v[13] = Double(newValue.rawValue) } }
  /// warmth and tint mean toning in black and white, so they start afresh when the film type changes
  var bw: Bool { get { v[14] != 0 } set { if newValue != bw { for i in [22, 23, 25, 26, 33, 34] { v[i] = 0 } }; v[14] = newValue ? 1 : 0 } }
  /// what the film turned out to be
  var film: String { ["Colour film", "Kodak film", "Fujifilm (Japan)"][Int(v[12]) % 3] }
  /// another photo's sliders and look on this photo's own film, light and exposure
  mutating func copyLook(from o: FilmPrint) { var src = o; if !src.old { renew() } else if !old { src.renew() }; let light = v[10...11]; v.replaceSubrange(13...15, with: src.v[13...15]); v.replaceSubrange(18...39, with: src.v[18...39]); v.replaceSubrange(10...11, with: light); let mine = tools.lights; tools = src.tools; tools.lights = mine }
  mutating func reset() { let keep = bw; v[13] = 0; v[15] = 0; for i in 18...35 { v[i] = 0 }; self[.light] = v[0] < 3 ? 0.5 : Slider.light.normal; if !old && !keep { self[.warmth] = 0.10 }; bw = keep; tools = PrintTools() }
  /// made with an earlier version, so it keeps the colours it had
  var old: Bool { v[0] < Double(NF_VERSION) }
  /// this version's colours, with the same sliders
  mutating func renew() { guard old, var p = photo else { return }; nf_renew(&p); v = FilmPrint(p).v }
  /// how much of the lens blur is taken out of full-size pictures, in percent; stored so that 0 means the usual 70
  static let usualDetail = 70.0
  var detail: Double { get { min(max((1 + self[.detail]) * Self.usualDetail, 0), 100) } set { self[.detail] = newValue / Self.usualDetail - 1 } }
  /// how many stops more light this scan could have had before the clear film would be too bright for the sensor
  var room: Double { max(0, -log2(max(v[1], v[2], v[3]) / 0.85)) }
  /// ready-made styles, for colour or black and white
  static func styles(bw: Bool) -> [String] { (0..<Int32(NF_STYLES)).compactMap { nf_style_name(bw ? 1 : 0, $0).map { String(cString: $0) } } }
  mutating func style(_ i: Int) { guard var p = photo else { return }; nf_style(&p, Int32(i)); v = FilmPrint(p).v; if !old { tools.tone = 2 } }
  /// print like another photo. On the same film also with the same light and exposure (true), else only its look (false)
  @discardableResult mutating func match(_ o: FilmPrint) -> Bool { guard var p = photo, var q = o.photo else { return false }; let same = nf_match(&p, &q) != 0; v = FilmPrint(p).v; let mine = tools.lights; tools = o.tools; tools.lights = mine; return same }
  /// the user's own styles are kept with the slider presets, so they reach every device the same way
  private static let own = [13] + Array(18...23) + Array(25...34)
  func preset(named name: String) -> SliderPreset { SliderPreset(name: name, entries: Self.own.map { .init(key: "film.\($0)", low: -1, high: 2, value: v[$0]) }) }
  mutating func apply(_ s: SliderPreset) { for i in Self.own { v[i] = s.entries.first { $0.key == "film.\(i)" }.map { min(max($0.value, i == 13 || i == 31 ? 0 : -1), i == 13 ? 2 : 1) } ?? 0 }; v[13] = v[13].rounded() }
  /// the user tapped something grey; d: its densities over the film edge
  mutating func grey(at c: [Double]) { guard var p = photo else { return }; let rim = [v[1], v[2], v[3]], d = (0..<3).map { Float(-log10(max(c[$0] / rim[$0], 1e-4))) }; nf_grey(&p, d); let s = FilmPrint(p); v = s.v }

  // MARK: in the photo's settings
  // The older curves stay underneath, for Lightroom and older versions of this app. If anything else changes them, this no longer applies.
  private static func mark(_ s: Obj) -> Int { var sum = 0, i = 1; for k in ["ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"] { for x in flat(s[k] ?? .null) { sum = (sum + i * Int((x * 10).rounded())) % 1_000_003; i += 1 } }; return sum }
  init?(settings s: Obj) { guard let t = s[Self.key]?.string, let cut = t.firstIndex(of: " "), Int(t[..<cut]) == Self.mark(s) else { return nil }; self.init(text: String(t[t.index(after: cut)...]) + "|" + (s[PrintTools.key]?.string ?? "")) }
  func write(to s: inout Obj) { s[Self.key] = .str("\(Self.mark(s)) " + numbers); let t = tools.text; if !t.isEmpty || s[PrintTools.key] != nil { s[PrintTools.key] = .str(t) } }

  // MARK: tables for the renderers
  /// camera colour -> density: the same for every photo
  static let curve = Table(raw: { nf_bake(nil, 0, nil, $0, nil) })
  /// n: steps of the colour table. 49 for colour Accurate, 33 for other previews, 97 for files
  /// the last few tables: moving a light or detail tool does not change the colours
  private static let baked = Locked([(key: String, gain: [Double], lut: [Float])]())
  func bake(_ n: Int) -> (gain: [Double], lut: [Float])? {
    let key = "\(n) \(numbers)|\(tools.colourOnly.text)"
    if let hit = Self.baked.use({ $0.first { $0.key == key } }) { return (hit.gain, hit.lut) }
    guard let made = make(n) else { return nil }
    if n < 97 { Self.baked.use { $0.append((key, made.gain, made.lut)); if $0.count > 4 { $0.removeFirst() } } }
    return made
  }
  private func make(_ n: Int) -> (gain: [Double], lut: [Float])? { guard var p = photo else { return nil }; var g = [Float](repeating: 0, count: 3), l = [Float](repeating: 0, count: 3 * n * n * n); nf_bake(&p, Int32(n), &g, nil, &l); return (g.map(Double.init), l) }
}
/// The tools of 4.0 as one photo has them. What they do is in c/tools.c; the text is what nf_tools reads.
struct PrintTools: Equatable {
  static let key = "NegativesPrint"
  struct Point: Equatable { var x, y: Double }
  /// a dodge or burn. ellipse: middle and half width and height; gradient: from all to nothing; outside: everything but an ellipse. Places are parts of the uncropped picture
  struct Light: Equatable, Identifiable {
    enum Kind: Int, CaseIterable { case ellipse = 1, gradient, outside }
    var id = UUID(), kind = Kind.ellipse, x = 0.5, y = 0.5, x2 = 0.2, y2 = 0.2, feather = 0.6, exposure = 0.0, warmth = 0.0, tint = 0.0
    static func == (a: Light, b: Light) -> Bool { a.kind == b.kind && a.numbers == b.numbers }
    var numbers: [Double] { [x, y, x2, y2, feather, exposure, warmth, tint] }
  }
  enum Curve: Int, CaseIterable, Identifiable { case all = 0, red, green, blue; var id: Int { rawValue }; var word: String { ["curve", "red", "green", "blue"][rawValue] }; var title: String { ["All", "Red", "Green", "Blue"][rawValue] } }
  static let colours = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
  static let straight = [Point(x: 0, y: 0), Point(x: 1, y: 1)], mostPoints = Int(NF_POINTS), mostLights = Int(NF_LIGHTS)
  var tone = 0
  var curves = [[Point]](repeating: PrintTools.straight, count: 4)
  /// per colour: hue, saturation, brightness
  var mix = [[Double]](repeating: [0, 0, 0], count: 8)
  var vibrance = 0.0, vignette = 0.0, middle = 0.5, clarity = 0.0, mask = 0.0, sharp = 0.0, radius = 3.0, grain = 0.0, even = 0.0
  /// 1: grain is sharpened like the picture, as it is on the film (X-Trans). 0: as soft as the scanning lens left it
  var real = 0.0
  var lights: [Light] = []
  init() {}
  private static let numbers: [(String, WritableKeyPath<PrintTools, Double>, Double)] = [("vibrance", \.vibrance, 0), ("vignette", \.vignette, 0), ("middle", \.middle, 0.5), ("clarity", \.clarity, 0), ("mask", \.mask, 0), ("sharp", \.sharp, 0), ("radius", \.radius, 3), ("grain", \.grain, 0), ("even", \.even, 0), ("real", \.real, 0)]
  init(text: String) {
    var t = NFTools(); guard !text.isEmpty, nf_tools(&t, text) != 0 else { return }
    for part in text.split(separator: ";").dropFirst() {
      let q = part.split(separator: "=", maxSplits: 1); guard q.count == 2 else { continue }
      let v = q[1].split(separator: ",").compactMap { Double($0) }, k = String(q[0])
      if k == "tone", let x = v.first { tone = Int(x) }
      else if k == "mix", v.count == 24 { mix = (0..<8).map { Array(v[(3 * $0)..<(3 * $0 + 3)]) } }
      else if k == "light", v.count == 9, let kind = Light.Kind(rawValue: Int(v[0])) { lights.append(Light(kind: kind, x: v[1], y: v[2], x2: v[3], y2: v[4], feather: v[5], exposure: v[6], warmth: v[7], tint: v[8])) }
      else if let c = Curve.allCases.first(where: { $0.word == k }), v.count >= 4, v.count % 2 == 0 { curves[c.rawValue] = stride(from: 0, to: v.count, by: 2).map { Point(x: v[$0], y: v[$0 + 1]) } }
      else if let n = Self.numbers.first(where: { $0.0 == k }), let x = v.first { self[keyPath: n.1] = x }
    }
  }
  var text: String {
    func f(_ v: [Double]) -> String { v.map { String(format: "%.4g", $0) }.joined(separator: ",") }
    var t = tone > 0 ? ";tone=\(tone)" : ""
    for c in Curve.allCases where curves[c.rawValue] != Self.straight { t += ";\(c.word)=" + curves[c.rawValue].map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: ",") }
    if mix.contains(where: { $0 != [0, 0, 0] }) { t += ";mix=" + f(mix.flatMap { $0 }) }
    for n in Self.numbers where self[keyPath: n.1] != n.2 { t += ";\(n.0)=" + f([self[keyPath: n.1]]) }
    for l in lights { t += ";light=\(l.kind.rawValue)," + f(l.numbers) }
    return t.isEmpty ? "" : "1" + t
  }
  /// the curve as it is used, n heights from left to right
  func line(_ c: Curve, _ n: Int) -> [Double] {
    var t = NFTools(); guard nf_tools(&t, text) != 0 else { return [] }
    return (0..<n).map { Double(nf_curve(&t, Int32(c.rawValue), Float($0) / Float(n - 1))) } }
  /// what the colour table depends on
  var colourOnly: PrintTools { var t = PrintTools(); t.tone = tone; t.curves = curves; t.mix = mix; t.vibrance = vibrance; return t }
  /// changes the light before the table: vignette, clarity, contrast mask, sharpness, grain, dodge and burn
  var spatial: Bool { vignette != 0 || clarity != 0 || mask != 0 || sharp != 0 || grain != 0 || even != 0 || lights.contains { $0.exposure != 0 || $0.warmth != 0 || $0.tint != 0 } }
  var colourful: Bool { colourOnly.text != (tone > 0 ? "1;tone=\(tone)" : "") }
}
/// the maps nf_finish makes from one photo and its tools
final class Finish {
  let p: UnsafeMutablePointer<NRFinish>
  /// width of the full-size picture, for the distances of sharpness and grain
  var across = 0.0
  init(_ p: UnsafeMutablePointer<NRFinish>) { self.p = p }
  deinit { nr_finish_free(p) }
}
/// Dust and hairs the user pointed at. They belong to one photo and travel with its settings; the repair itself is nr_heal in c/optics.c.
struct DustMarks: Equatable {
  static let key = "NegativesDust"
  static let most = Int(NR_MARKS)
  /// the largest radius, as a part of the picture's width
  static let widest = 0.025
  /// a dot (both ends the same) or a hair, in parts of the picture's width and height as it lies on the sensor. r: part of the width
  struct Mark: Equatable { var x, y, x2, y2, r: Double }
  var list: [Mark] = []
  init() {}
  init(_ s: Obj) {
    let v = DustMarks.text(s).split(separator: " ").map { Double($0) ?? .nan }
    guard v.first == 1 else { return }
    for i in stride(from: 1, to: v.count - 4, by: 5) where list.count < DustMarks.most {
      let m = v[i..<i + 5]
      if m.allSatisfy({ $0 >= 0 && $0 <= 1 }), v[i + 4] > 0 { list.append(Mark(x: v[i], y: v[i + 1], x2: v[i + 2], y2: v[i + 3], r: v[i + 4])) }
    }
  }
  /// as nr_raw_marks wants it; "" without any
  static func text(_ s: Obj) -> String { s[key]?.string ?? "" }
  var text: String { list.isEmpty ? "" : "1" + list.map { String(format: " %.5f %.5f %.5f %.5f %.6f", $0.x, $0.y, $0.x2, $0.y2, $0.r) }.joined() }
  /// "" rather than nothing: the plug-in side only ever adds keys
  func write(to s: inout Obj) { if !list.isEmpty || s[Self.key] != nil { s[Self.key] = .str(text) } }
  /// the mark under a point, the newest first. tall: the picture's height over its width
  func hit(_ x: Double, _ y: Double, tall: Double) -> Int? {
    list.lastIndex { m in
      let dx = m.x2 - m.x, dy = (m.y2 - m.y) * tall, px = x - m.x, py = (y - m.y) * tall, l = dx * dx + dy * dy
      let t = l > 0 ? min(1, max(0, (px * dx + py * dy) / l)) : 0
      return hypot(px - t * dx, py - t * dy) <= m.r
    }
  }
}
// Zoom and export share a cache key. Explicit choices always override the batch default.
func fileQuality(_ s: Obj, best: Bool, clean: Bool, period: Int = 6) -> Int32 {
  guard let f = FilmPrint(settings: s) else { return best ? 1 : 0 }
  var q = NR_FILM + Int32(f.detail.rounded())
  let automatic = clean && f.v[0] >= 2 && period == 6
  func enabled(_ slider: FilmPrint.Slider) -> Bool { f[slider] == 0 ? automatic : f[slider] > 0 }
  if enabled(.dust) { q |= NR_DUST; if f.bw { q |= NR_GREY } }
  if enabled(.fringe) { q |= NR_FRINGE }
  if !f.old { q |= period == 2 ? NR_BAYER_FIX : f.tools.real > 0 ? 0 : NR_TEXTURE }
  q |= Int32((100 * f[.chroma]).rounded()) * NR_CHROMA_STEP
  q |= Int32((100 * f[.grain]).rounded()) * NR_GRAIN_STEP
  return q
}
func rawQuality(_ s: Obj, best: Bool) -> Int32 { fileQuality(s, best: best, clean: false) }
extension Info { /// cameras with the sensor the colours were tuned on
  var filmCamera: Int32 { ["X-T4", "X-T3", "X-T30", "X-T30 II", "X-PRO3", "X100V", "X-S10", "X-E4"].contains(model.uppercased().replacingOccurrences(of: "FUJIFILM ", with: "")) ? 1 : 0 } }
/// learn the film from these scans, in the order they were taken, and make a print of each
/// times: when each was scanned, in seconds, 0 for not known: a pause while the next roll is loaded helps to tell rolls apart
/// known: films learned before, for when there are only a few photos now. rolls: which roll of film each photo is on
func filmPrints(_ scans: [(NFScan, Int32)], times: [Double] = [], known: [FilmPrint] = []) -> (prints: [FilmPrint], rolls: [Int]) {
  var out = [NFPhoto](repeating: NFPhoto(), count: scans.count), film = [Int32](repeating: 0, count: scans.count); let old = known.compactMap(\.photo)
  _ = nf_film_timed(scans.map(\.0), scans.map(\.1), times.count == scans.count ? times : nil, Int32(scans.count), old, Int32(old.count), &out, &film)
  return (out.map(FilmPrint.init), film.map(Int.init)) }
/// one scan's film edge and densities, small enough to keep
extension NFScan { var data: Data { withUnsafeBytes(of: self) { Data($0) } }
  init?(_ d: Data) { guard d.count == MemoryLayout<NFScan>.size else { return nil }; self.init(); _ = withUnsafeMutableBytes(of: &self) { d.copyBytes(to: $0) } } }
