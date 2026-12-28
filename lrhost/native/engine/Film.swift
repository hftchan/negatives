// Film Lab 2 on this side of the C engine (c/film.c): what one photo's conversion is, how it is stored, and how it becomes a Plan.
// Why it works the way it does: docs/COLOUR-RESEARCH.md
import Foundation

/// One photo's conversion: what was measured from its film, and the sliders. A row of numbers, the same on every device.
struct FilmPrint: Equatable {
  enum Look: Int, CaseIterable, Identifiable { case accurate = 0, kodak, fuji
    var id: Int { rawValue }
    var title: String { ["Accurate", "Kodak paper", "Fuji paper"][rawValue] } }
  /// places in the row; see nf_save in c/film.c. All run from -1 to 1 except exposure (stops) and light (0 to 1)
  enum Slider: Int { case exposure = 15, contrast = 18, highlights, shadows, blacks, warmth, tint, light, shadowWarmth, highlightWarmth, saturation, skies, stone, leaves
    var normal: Double { self == .light ? 0.5 : 0 } }
  static let key = "NegativesFilm"
  private(set) var v: [Double]
  init(_ p: NFPhoto) { var p = p; v = [Double](repeating: 0, count: Int(NF_VALUES)); nf_save(&p, &v) }
  init?(text: String) { v = text.split(separator: " ").map { Double($0) ?? .nan }; guard v.count == Int(NF_VALUES), photo != nil else { return nil } }
  var text: String { v.map { String(format: "%.6g", $0) }.joined(separator: " ") }
  var photo: NFPhoto? { var p = NFPhoto(); return nf_load(v, Int32(v.count), &p) != 0 ? p : nil }
  /// One print of every film that was learned from a whole roll (eight photos or more), out of all the prints in the library
  static func films(_ prints: [String]) -> [FilmPrint] { var seen: [[Double]: (n: Int, print: FilmPrint)] = [:]
    for q in prints.compactMap(FilmPrint.init(text:)) where !q.bw { seen[Array(q.v[4...9]), default: (0, q)].n += 1 }
    return seen.values.filter { $0.n >= 8 }.map(\.print) }
  subscript(_ s: Slider) -> Double { get { v[s.rawValue] } set { v[s.rawValue] = newValue } }
  var look: Look { get { Look(rawValue: Int(v[13])) ?? .accurate } set { v[13] = Double(newValue.rawValue) } }
  var bw: Bool { get { v[14] != 0 } set { v[14] = newValue ? 1 : 0 } }
  /// what the film turned out to be
  var film: String { ["Colour film", "Kodak film", "Fujifilm (Japan)"][Int(v[12]) % 3] }
  /// another photo's sliders and look on this photo's own film, light and exposure
  mutating func copyLook(from o: FilmPrint) { let light = v[10...11]; v.replaceSubrange(13...15, with: o.v[13...15]); v.replaceSubrange(18...30, with: o.v[18...30]); v.replaceSubrange(10...11, with: light) }
  mutating func reset() { let keep = bw; v[13] = 0; v[15] = 0; for i in 18...30 { v[i] = 0 }; self[.light] = 0.5; bw = keep }
  /// the user tapped something grey; d: its densities over the film edge
  mutating func grey(at c: [Double]) { guard var p = photo else { return }; let rim = [v[1], v[2], v[3]], d = (0..<3).map { Float(-log10(max(c[$0] / rim[$0], 1e-4))) }; nf_grey(&p, d); let s = FilmPrint(p); v = s.v }

  // MARK: in the photo's settings
  // The older curves stay underneath, for Lightroom and older versions of this app. If anything else changes them, this no longer applies.
  private static func mark(_ s: Obj) -> Int { var sum = 0, i = 1; for k in ["ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"] { for x in flat(s[k] ?? .null) { sum = (sum + i * Int((x * 10).rounded())) % 1_000_003; i += 1 } }; return sum }
  init?(settings s: Obj) { guard let t = s[Self.key]?.string, let cut = t.firstIndex(of: " "), Int(t[..<cut]) == Self.mark(s) else { return nil }; self.init(text: String(t[t.index(after: cut)...])) }
  func write(to s: inout Obj) { s[Self.key] = .str("\(Self.mark(s)) " + text) }

  // MARK: tables for the renderers
  /// camera colour -> density: the same for every photo
  static let curve = Table(raw: { nf_bake(nil, 0, nil, $0, nil) })
  /// n: steps of the colour table. 33 while editing, 49 for files
  func bake(_ n: Int) -> (gain: [Double], lut: [Float])? { guard var p = photo else { return nil }; var g = [Float](repeating: 0, count: 3), l = [Float](repeating: 0, count: 3 * n * n * n); nf_bake(&p, Int32(n), &g, nil, &l); return (g.map(Double.init), l) }
}
extension Info { /// cameras with the sensor the colours were tuned on
  var filmCamera: Int32 { ["X-T4", "X-T3", "X-T30", "X-T30 II", "X-PRO3", "X100V", "X-S10", "X-E4"].contains(model.uppercased().replacingOccurrences(of: "FUJIFILM ", with: "")) ? 1 : 0 } }
/// learn the film from these scans, in the order they were taken, and make a print of each
/// known: films learned before, for when there are only a few photos now
func filmPrints(_ scans: [(NFScan, Int32)], known: [FilmPrint] = []) -> (prints: [FilmPrint], films: [Int]) {
  var out = [NFPhoto](repeating: NFPhoto(), count: scans.count), film = [Int32](repeating: 0, count: scans.count); let old = known.compactMap(\.photo)
  _ = nf_film_known(scans.map(\.0), scans.map(\.1), Int32(scans.count), old, Int32(old.count), &out, &film); return (out.map(FilmPrint.init), film.map(Int.init)) }
/// one scan's film edge and densities, small enough to keep
extension NFScan { var data: Data { withUnsafeBytes(of: self) { Data($0) } }
  init?(_ d: Data) { guard d.count == MemoryLayout<NFScan>.size else { return nil }; self.init(); _ = withUnsafeMutableBytes(of: &self) { d.copyBytes(to: $0) } } }
