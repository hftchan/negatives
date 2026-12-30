// Develop settings + camera profile -> the numbers and tables the C and Metal renderers use. After the public DNG specification; same maths as the web version.
import Foundation
typealias M3 = [Double]
func inv3(_ m: M3) -> M3 { func c(_ i: Int, _ j: Int, _ k: Int, _ l: Int) -> Double { m[i] * m[j] - m[k] * m[l] }
  let r: M3 = [c(4, 8, 5, 7), c(2, 7, 1, 8), c(1, 5, 2, 4), c(5, 6, 3, 8), c(0, 8, 2, 6), c(2, 3, 0, 5), c(3, 7, 4, 6), c(1, 6, 0, 7), c(0, 4, 1, 3)], D: Double = m[0] * r[0] + m[1] * r[3] + m[2] * r[6]; return r.map { $0 / D } }
func mul(_ a: M3, _ b: M3) -> M3 { var r = M3(repeating: 0, count: 9); for i in 0..<3 { for j in 0..<3 { var t: Double = 0; for k in 0..<3 { t += a[3 * i + k] * b[3 * k + j] }; r[3 * i + j] = t } }; return r }
func mv(_ m: M3, _ v: [Double]) -> [Double] { (0..<3).map { (i: Int) -> Double in let a: Double = m[3 * i] * v[0], b: Double = m[3 * i + 1] * v[1]; return a + b + m[3 * i + 2] * v[2] } }
enum Space: String, CaseIterable, Codable, Identifiable { case sRGB, p3 = "Display P3", adobe = "AdobeRGB", proPhoto = "ProPhotoRGB"; var id: String { rawValue }
  static let toPP: M3 = [1.3459433, -0.2556075, -0.0511118, -0.5445989, 1.5081673, 0.0205351, 0, 0, 1.2118128], fromPP = inv3(toPP)
  static let xyz: [Space: M3] = [.sRGB: [3.1338561, -1.6168667, -0.4906146, -0.9787684, 1.9161415, 0.0334540, 0.0719453, -0.2289914, 1.4052427], .adobe: [1.9624274, -0.6105343, -0.3413404, -0.9787684, 1.9161415, 0.0334540, 0.0286869, -0.1406752, 1.3487655], .p3: [2.4040448, -0.9898658, -0.3976292, -0.8422267, 1.7988438, 0.0160386, 0.0482051, -0.0974288, 1.2737690]]
  /// from linear ProPhoto to this space
  var matrix: M3 { Space.xyz[self].map { mul($0, Space.fromPP) } ?? [1, 0, 0, 0, 1, 0, 0, 0, 1] }
  var curve: Int32 { self == .adobe ? 1 : self == .proPhoto ? 2 : 0 } }
/// 4096 steps between 0 and 1
final class Table { static let N = 4096; let p = UnsafeMutablePointer<Float>.allocate(capacity: Table.N + 2)
  private static let identity = Table { $0 }
  private static let compositions = Locked([(inputs: [Table], result: Table)]())
  // Source tables are immutable and already interned by curve(). Keep the inputs
  // alive so an allocator reusing an old address can never cause a false hit.
  static func compose(_ inputs: [Table]) -> Table {
    if inputs.isEmpty { return identity }
    if inputs.count == 1 { return inputs[0] }
    if let hit = compositions.use({ entries in
      entries.last { $0.inputs.elementsEqual(inputs, by: { $0 === $1 }) }?.result
    }) { return hit }
    let result = Table { x in inputs.reduce(x) { $1.at($0) } }
    compositions.use {
      if $0.count >= 16 { $0.removeFirst() }
      $0.append((inputs, result))
    }
    return result
  }
  init(_ f: (Double) -> Double) { for i in 0...(Table.N + 1) { p[i] = Float(f(min(Double(i) / Double(Table.N), 1))) } }
  init(raw f: (UnsafeMutablePointer<Float>) -> Void) { f(p) }
  init(spline pts: [Double]) { pts.withUnsafeBufferPointer { nr_spline($0.baseAddress, Int32($0.count), p) } }
  deinit { p.deallocate() }
  func at(_ x: Double) -> Double { let x = x <= 0 ? 0 : x >= 1 ? Double(Table.N) : x * Double(Table.N), i = Int(x); return Double(p[i]) + Double(p[i + 1] - p[i]) * (x - Double(i)) } }
final class Cube { let p: UnsafeMutablePointer<Float>, n: Int; init(_ a: [Float]) { n = a.count; p = .allocate(capacity: max(1, n)); p.initialize(from: a, count: n) }; deinit { p.deallocate() } }
// colour temperature and tint: Robertson's method, as in the DNG SDK
private let ROB: [Double] = [0, 0.18006, 0.26352, -0.24341, 10, 0.18066, 0.26589, -0.25479, 20, 0.18133, 0.26846, -0.26876, 30, 0.18208, 0.27119, -0.28539, 40, 0.18293, 0.27407, -0.30470, 50, 0.18388, 0.27709, -0.32675, 60, 0.18494, 0.28021, -0.35156, 70, 0.18611, 0.28342, -0.37915, 80, 0.18740, 0.28668, -0.40955, 90, 0.18880, 0.28997, -0.44278, 100, 0.19032, 0.29326, -0.47888, 125, 0.19462, 0.30141, -0.58204, 150, 0.19962, 0.30921, -0.70471, 175, 0.20525, 0.31647, -0.84901, 200, 0.21142, 0.32312, -1.0182, 225, 0.21807, 0.32909, -1.2168, 250, 0.22511, 0.33439, -1.4512, 275, 0.23247, 0.33904, -1.7298, 300, 0.24010, 0.34308, -2.0637, 325, 0.24792, 0.34655, -2.4681, 350, 0.25591, 0.34951, -2.9641, 375, 0.26400, 0.35200, -3.5814, 400, 0.27218, 0.35407, -4.3633, 425, 0.28039, 0.35577, -5.3762, 450, 0.28863, 0.35714, -6.7262, 475, 0.29685, 0.35823, -8.5955, 500, 0.30505, 0.35907, -11.324, 525, 0.31320, 0.35968, -15.628, 550, 0.32129, 0.36011, -23.325, 575, 0.32931, 0.36038, -40.770, 600, 0.33724, 0.36051, -116.45]
private func rb(_ i: Int) -> [Double] { Array(ROB[(4 * i)..<(4 * i + 4)]) }; private func dir(_ t: Double) -> [Double] { let h = hypot(1, t); return [1 / h, t / h] }; private let NR = 31
func tt2xy(_ T: Double, _ tint: Double) -> [Double] { let r = 1e6 / T, off = tint / -3000; var i = 0; while i < NR - 2 && r >= rb(i + 1)[0] { i += 1 }; let a = rb(i), b = rb(i + 1), f = (b[0] - r) / (b[0] - a[0]); var u = a[1] * f + b[1] * (1 - f), v = a[2] * f + b[2] * (1 - f); let p = dir(a[3]), q = dir(b[3]), e = [p[0] * f + q[0] * (1 - f), p[1] * f + q[1] * (1 - f)], h = hypot(e[0], e[1]); u += e[0] / h * off; v += e[1] / h * off; return [1.5 * u / (u - 4 * v + 2), v / (u - 4 * v + 2)] }
func xy2tt(_ xy: [Double]) -> [Double] { let x = xy[0], y = xy[1], u = 2 * x / (1.5 - x + 6 * y), v = 3 * y / (1.5 - x + 6 * y); var last = 0.0; for i in 1..<NR { let R = rb(i), d = dir(R[3]); var dt = -(u - R[1]) * d[1] + (v - R[2]) * d[0]; if dt <= 0 || i == NR - 1 { dt = -min(dt, 0); let Q = rb(i - 1), f = i == 1 ? 0 : dt / (last + dt), p = dir(Q[3]), e = [p[0] * f + d[0] * (1 - f), p[1] * f + d[1] * (1 - f)], h = hypot(e[0], e[1]), uu = u - (Q[1] * f + R[1] * (1 - f)), vv = v - (Q[2] * f + R[2] * (1 - f)); return [1e6 / (Q[0] * f + R[0] * (1 - f)), (uu * e[0] + vv * e[1]) / h * -3000] }; last = dt }; return [5000, 0] }
private func xyz(_ p: [Double]) -> [Double] { [p[0] / p[1], 1, (1 - p[0] - p[1]) / p[1]] }
private let BR: M3 = [0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296]
private func adapt(_ w: [Double]) -> M3 { let a = mv(BR, [0.9642, 1, 0.8249]), b = mv(BR, w); return mul(inv3(BR), mul([a[0] / b[0], 0, 0, 0, a[1] / b[1], 0, 0, 0, a[2] / b[2]], BR)) }
struct Fail: LocalizedError { let t: String; init(_ t: String) { self.t = t }; var errorDescription: String? { t } }
extension Data { func u16(_ o: Int) -> Int { Int(self[startIndex + o]) | Int(self[startIndex + o + 1]) << 8 }; func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }; func f32(_ o: Int) -> Float { Float(bitPattern: UInt32(u32(o))) }; func i32(_ o: Int) -> Double { Double(Int32(bitPattern: UInt32(u32(o)))) } }
/// Decoded HSV and tone curve data shared across camera profiles.
final class SharedDCPBlobs { let raw: [Data]; private var curves: [Int: Table] = [:]; private var cubes: [Int: Cube] = [:]; private let lock = NSLock()
  init(_ raw: [Data]) { self.raw = raw }
  func curve(at idx: Int) -> Table? { lock.lock(); defer { lock.unlock() }; if let t = curves[idx] { return t }; guard idx < raw.count else { return nil }; let d = raw[idx], n = d.count / 4; guard n >= 4 else { return nil }; let c = (0..<n).map { Double(d.f32(4 * $0)) }; let t = Table { x in var i = 0; while i < c.count - 4 && x > c[i + 2] { i += 2 }; return c[i + 1] + (c[i + 3] - c[i + 1]) * (x - c[i]) / (c[i + 2] - c[i]) }; curves[idx] = t; return t }
  func cube(at idx: Int, minCount: Int) -> Cube? { lock.lock(); defer { lock.unlock() }; if let c = cubes[idx] { return c }; guard idx < raw.count else { return nil }; let d = raw[idx], n = d.count / 4; guard n >= minCount else { return nil }; let f = (0..<n).map { d.f32(4 * $0) }; let c = Cube(f); cubes[idx] = c; return c } }
/// a camera profile (.dcp)
final class Profile { struct Tag { let type: Int, count: Int, data: Data }; var tags: [Int: Tag] = [:], CM: [M3] = [], curve: Table?, bl = 0.0, H: Int32 = 0, S: Int32 = 0, V: Int32 = 0, hsv: Cube?, srgb = false, camera = ""
  private var temperatures = (2850.0, 6500.0)
  // EXIF light source codes, with nominal temperatures from DNG SDK
  // IlluminantToTemperature. Keep the order paired with the matrix tags.
  private static let kelvin: [Int: Double] = [
    1: 5500, 2: 4150, 3: 2850, 4: 5500, 9: 5500, 10: 6500, 11: 7500,
    12: 6400, 13: 5050, 14: 4150, 15: 3525, 16: 2925, 17: 2850, 18: 5500,
    19: 6500, 20: 5500, 21: 6500, 22: 7500, 23: 5000, 24: 3200
  ]
  struct FourChannel: LocalizedError {
    var errorDescription: String? { "This camera uses a four-channel profile. Negatives currently supports RGB profiles." }
  }
  init(_ d: Data) throws { let size = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8]; guard d.count > 10 else { throw Fail("The camera profile is damaged") }; let n = d.u16(8); guard d.count >= 10 + 12 * n else { throw Fail("The camera profile is damaged") }
    for i in 0..<n { let o = 10 + 12 * i, t = d.u16(o), y = d.u16(o + 2), c = d.u32(o + 4); guard y < 13 else { continue }; let z = size[y] * c, p = z > 4 ? d.u32(o + 8) : o + 8; guard p + z <= d.count else { throw Fail("The camera profile is damaged") }; tags[t] = Tag(type: y, count: c, data: Data(d[(d.startIndex + p)..<(d.startIndex + p + z)])) }
    try decodeTags(shared: nil, blobIdx: [:]) }
  /// Load a packed profile without duplicating shared tables.
  init(packTags arr: [J], shared: SharedDCPBlobs) throws { var bidx: [Int: Int] = [:]
    for e in arr { guard let a = e.array, a.count == 4, let t = a[0].int, let y = a[1].int, let c = a[2].int else { continue }
      if let bi = a[3].int, bi >= 0, bi < shared.raw.count { tags[t] = Tag(type: y, count: c, data: shared.raw[bi]); bidx[t] = bi }
      else if let s = a[3].string, let d = Data(base64Encoded: s) { tags[t] = Tag(type: y, count: c, data: d) } }
    try decodeTags(shared: shared, blobIdx: bidx) }
  /// Pure-offline synthesized fallback profile from LibRaw's embedded cam_xyz matrix (when offline and camera is not in any DCP pack)
  init?(synthesized camera: String, camXYZ: [Double], template: Profile?) { guard camXYZ.count == 9, camXYZ.contains(where: { abs($0) > 1e-6 }) else { return nil }
    self.camera = camera; let d65ToD50 = adapt([0.95047, 1, 1.08883]), cmD50 = mul(camXYZ, inv3(d65ToD50)); CM = [cmD50, cmD50]
    if let tpl = template { curve = tpl.curve; H = tpl.H; S = tpl.S; V = tpl.V; hsv = tpl.hsv; srgb = tpl.srgb; for t in [50940, 50981, 50982, 51108] { if let g = tpl.tags[t] { tags[t] = g } } } }
  private func decodeTags(shared: SharedDCPBlobs?, blobIdx: [Int: Int]) throws {
    func rat(_ t: Int) throws -> [Double] {
      guard let g = tags[t], g.type == 10 || g.type == 5, g.count > 0, g.count == g.data.count / 8 else { throw Fail("Invalid camera calibration data") }
      let values = (0..<g.count).map { g.data.i32(8 * $0) / g.data.i32(8 * $0 + 4) }
      guard values.allSatisfy(\.isFinite) else { throw Fail("Invalid camera calibration value") }
      return values
    }
    func fl(_ t: Int) -> [Float] { tags[t].map { g in (0..<g.count).map { g.data.f32(4 * $0) } } ?? [] }
    camera = tags[50708].map { String(decoding: $0.data.prefix { $0 != 0 }, as: UTF8.self) } ?? ""
    if tags[50721]?.count == 12 || tags[50722]?.count == 12 { throw FourChannel() }
    let a = try rat(50721)
    let b = tags[50722] == nil ? a : try rat(50722)
    guard a.count == 9, b.count == 9 else { throw Fail("The camera profile has no RGB colour matrix") }
    CM = [a, b]
    if let first = tags[50778], first.data.count == 2, let second = tags[50779], second.data.count == 2,
       let low = Profile.kelvin[first.data.u16(0)], let high = Profile.kelvin[second.data.u16(0)] {
      temperatures = (low, high)
    }
    if tags[51109] != nil { bl = try rat(51109)[0] }
    if let s = shared, let bi = blobIdx[50940] { curve = s.curve(at: bi) } else { let c = fl(50940).map(Double.init); if c.count >= 4 { curve = Table { x in var i = 0; while i < c.count - 4 && x > c[i + 2] { i += 2 }; return c[i + 1] + (c[i + 3] - c[i + 1]) * (x - c[i]) / (c[i + 2] - c[i]) } } }
    if let g = tags[50981], tags[50982] != nil { H = Int32(g.data.u32(0)); S = Int32(g.data.u32(4)); V = Int32(g.data.u32(8)); if S > 1 { if let s = shared, let bi = blobIdx[50982] { hsv = s.cube(at: bi, minCount: Int(H * S * V) * 3) } else { let f = fl(50982); if f.count >= Int(H * S * V) * 3 { hsv = Cube(f) } } }; srgb = tags[51108].map { $0.data.u32(0) == 1 } ?? false } }
  func cm(_ xy: [Double]) -> M3 {
    let (a, b) = temperatures
    guard tags[50722] != nil, a != b else { return CM[0] }
    let t = xy2tt(xy)[0]
    let g = min(1, max(0, (1 / t - 1 / b) / (1 / a - 1 / b)))
    return (0..<9).map { CM[0][$0] * g + CM[1][$0] * (1 - g) }
  }
  func neutral2xy(_ n: [Double]) -> [Double] { var xy = [0.3457, 0.3585]; for _ in 0..<30 { let X = mv(inv3(cm(xy)), n), s = X[0] + X[1] + X[2], q = [X[0] / s, X[1] / s]; if abs(q[0] - xy[0]) + abs(q[1] - xy[1]) < 1e-7 { return q }; xy = q }; return xy } }
/// Lightroom's point curve: O(N) natural cubic spline in C, cached by point values so slider drags never recompute unchanged curves
private let curveCache = Locked<[[Double]: Table]>([:])
func pointCurve(_ pts: [Double]) -> Table {
  if let hit = curveCache.use({ $0[pts] }) { return hit }
  let t = Table(spline: pts)
  curveCache.use { if $0.count > 64 { $0.removeAll(keepingCapacity: true) }; $0[pts] = t }
  return t }
/// curves are written as [x,y,x,y] or ["x,y","x,y"]
func flat(_ c: J) -> [Double] { (c.array ?? []).flatMap { v -> [Double] in v.string.map { $0.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 } } ?? [v.number ?? 0] } }
func wholeImage(_ m: J) -> Bool {
  if case .bool(false) = m["CorrectionActive"] { return false }
  let masks = m["CorrectionMasks"].array ?? []
  guard masks.count == 1 else { return false }
  if case .bool(false) = masks[0]["MaskActive"] { return false }
  let r = masks[0]["CorrectionRangeMask"]
  return r["Type"].number == 2 && (r["LumRange"].string ?? "").hasPrefix("0.000000 0.000000 1.000000 1.000000")
}
private let RGB = ["Red", "Green", "Blue"]
private func channels(_ s: Obj) -> [[Table]] { let M = (s["MaskGroupBasedCorrections"]?.array ?? []).filter(wholeImage); return RGB.map { k in ([s["ToneCurvePV2012" + k] ?? .null] + M.map { $0[k + "Curve"] }).filter { !($0.array ?? []).isEmpty }.map { pointCurve(flat($0)) } } }
func num(_ s: Obj, _ k: String, _ d: Double = 0) -> Double { switch s[k] { case .num(let n)?: return n; case .str(let t)?: return Double(t) ?? d; default: return d } }
func whiteXY(_ p: Profile, _ neutral: [Double], _ s: Obj) -> [Double] { s["WhiteBalance"]?.string != "As Shot" && num(s, "Temperature") > 0 ? tt2xy(num(s, "Temperature"), num(s, "Tint")) : p.neutral2xy(neutral) }
/// how settings name their film look: by id, by table fingerprint or by name
func lookId(_ s: Obj) -> String { guard let l = s["Look"], l.object != nil else { return "" }; for v in [l["UUID"], l["Parameters"]["RGBTable"], l["Name"]] { if let t = v.string, !t.isEmpty { return t } }; return "" }
// Camera Calibration, measured on Camera Raw 18.7 by the RAWmakase project (MIT, licenses/RAWmakase.txt).
// Per slider (red hue, red saturation, green, blue) at -100, -50, 50, 100: what each output channel gains from red (a) and blue (b); green balances them, so grey stays grey.
private let calRows: [[Double]] = [[0.0257, -0.1685, 0.2119, 0.0985, -0.0398, -0.2825, 0.004, -0.0857, 0.1019, 0.0506, -0.0145, -0.1443, -0.0446, 0.0866, -0.1087, -0.0354, 0.0326, 0.1309, -0.0738, 0.1752, -0.2156, -0.0786, 0.0518, 0.2664],
  [-0.196, 0.2131, 0.2123, 0.0576, 0.0569, -0.3492, -0.1063, 0.1054, 0.1039, 0.0329, 0.0339, -0.1763, 0.0643, -0.1029, -0.1085, -0.0169, -0.0148, 0.1614, 0.1455, -0.206, -0.2114, -0.0375, -0.0406, 0.3279],
  [-0.2924, 0.0345, -0.0296, -0.1393, 0.0177, 0.3133, -0.155, 0.016, -0.0179, -0.0669, 0.015, 0.1557, 0.1194, -0.0144, 0.0137, 0.081, 0.003, -0.1671, 0.2611, -0.0265, 0.0288, 0.1568, -0.005, -0.3291],
  [-0.3696, 0.0381, 0.0365, 0.0095, 0.0117, -0.3949, -0.192, 0.0186, 0.0163, 0.0087, 0.0112, -0.1985, 0.1531, -0.0175, -0.0208, 0.0067, 0.0082, 0.1843, 0.3272, -0.0335, -0.0377, 0.0124, 0.0064, 0.3774],
  [0.3445, -0.0652, 0.0068, -0.6632, 0.3938, -0.0512, 0.1616, -0.0324, 0.0038, -0.3225, 0.1996, -0.0282, -0.2003, 0.0306, -0.0067, 0.3409, -0.1808, 0.0048, -0.3802, 0.0665, -0.0078, 0.6706, -0.3789, 0.0161],
  [-0.403, 0.0028, 0.0029, 0.3526, 0.3545, -0.0531, -0.2086, 0.0006, 0.0, 0.1795, 0.1817, -0.0305, 0.1706, 0.0007, -0.0031, -0.1633, -0.1654, 0.0116, 0.3629, -0.0002, -0.0044, -0.3399, -0.3308, 0.0325]]
/// the plug-in's colour models (Basic, Frontier, Noritsu) are made of these: a matrix for linear sRGB primaries
func calibration(_ s: Obj) -> M3? { var m: M3 = [1, 0, 0, 0, 1, 0, 0, 0, 1], any = false
  for (i, k) in ["RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"].enumerated() { let v = max(-1, min(1, num(s, k) / 100)); guard v != 0, v.isFinite else { continue }; any = true
    let x = abs(v) * 2, far = v < 0 ? 0 : 3, near = v < 0 ? 1 : 2, c = calRows[i]
    func at(_ q: Int) -> Double { let n = c[6 * near + q]; return x <= 1 ? n * x : n * (2 - x) + c[6 * far + q] * (x - 1) }
    for r in 0..<3 { let a = at(r), b = at(3 + r); m[3 * r] += a; m[3 * r + 1] -= a + b; m[3 * r + 2] += b } }
  return any ? m : nil }
/// Everything the renderers need for one photo's settings
final class Plan { let n: [Double], M: M3, e: Double, main: Table?, rgb: [Table], sat: Double, prof: Profile, plain: Bool, look: Look?, amount: Double, to: M3, from: M3
  /// set when light or detail tools are used: they need the picture itself, see light()
  let photo: NFPhoto?
  var finish: Finish?
  /// im: the whole picture, any size. b: the crop, for the vignette
  func light(_ im: UnsafePointer<UInt16>, _ w: Int, _ h: Int, _ b: [Double]) -> Finish? { guard var p = photo else { return nil }; let c = b.map(Float.init); return nf_finish(&p, im, Int32(w), Int32(h), c).map(Finish.init) }
  init(_ p: Profile, _ neutral: [Double], _ s: Obj, _ look: Look?, fine: Bool = false) { prof = p
    if let f = FilmPrint(settings: s), case let steps = fine ? 97 : ((f.look == .accurate && !f.bw) || f.tools.colourful ? 49 : 33), let b = f.bake(steps) { // Film Lab 2: camera colour -> density -> one colour table. The camera profile is not used
      let g = b.gain, one: M3 = [1, 0, 0, 0, 1, 0, 0, 0, 1]; plain = true; n = [1e6, 1e6, 1e6]; M = [g[0], 0, 0, 0, g[1], 0, 0, 0, g[2]]; e = 1; main = nil; rgb = [FilmPrint.curve, FilmPrint.curve, FilmPrint.curve]; sat = 1; self.look = Look(table: b.lut, n: steps); amount = 1; to = one; from = one; photo = f.tools.spatial ? f.photo : nil; return }
    photo = nil
    plain = false; self.look = look; amount = s["Look"]?["Amount"].number ?? 1; let xy = whiteXY(p, neutral, s), C = p.cm(xy); var n = mv(C, xyz(xy)); let mx = n.max()!; n = n.map { $0 / mx }; let m = mul(Space.toPP, mul(adapt(xyz(xy)), inv3(C))), w = mv(m, n); self.n = n; let bal: M3 = (0..<9).map { m[$0] / w[$0 / 3] }; if let k = calibration(s) { let P = mul(Space.toPP, inv3(Space.xyz[.sRGB]!)); M = mul(mul(P, mul(k, inv3(P))), bal) } else { M = bal }
    let tc = flat(s["ToneCurvePV2012"] ?? .null)
    let M = (s["MaskGroupBasedCorrections"]?.array ?? []).filter(wholeImage)
    var mains: [Table] = []
    if !tc.isEmpty, tc != [0, 0, 255, 255] { mains.append(pointCurve(tc)) }
    for mk in M { let mc = flat(mk["MainCurve"]); if !mc.isEmpty, mc != [0, 0, 255, 255] { mains.append(pointCurve(mc)) } }
    main = mains.isEmpty ? nil : Table.compose(mains)
    rgb = channels(s).map(Table.compose)
    e = pow(2, p.bl + num(s, "Exposure2012")); sat = s["ConvertToGrayscale"]?.bool == true ? -1 /* black and white */ : max(0, min(2, 1 + num(s, "Saturation") / 100))
    let prim = look.map { [Space.xyz[.sRGB]!, Space.xyz[.adobe]!, Space.toPP][min(2, $0.prim)] } ?? Space.toPP; to = mul(prim, Space.fromPP); from = inv3(to) }
  var curve: Table? { plain ? nil : prof.curve }
  var hsv: Cube? { plain ? nil : prof.hsv }
  func with<T>(_ f: (UnsafePointer<NRPlan>) -> T) -> T { var c = NRPlan(); func put(_ a: [Double], _ k: WritableKeyPath<NRPlan, (Float, Float, Float, Float, Float, Float, Float, Float, Float)>) { let v = a.map(Float.init); c[keyPath: k] = (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8]) }
    c.n = (Float(n[0]), Float(n[1]), Float(n[2])); put(M, \.M); c.e = Float(e); c.curve = curve.map { UnsafePointer($0.p) }; c.main = main.map { UnsafePointer($0.p) }; c.rgb = (UnsafePointer(rgb[0].p), UnsafePointer(rgb[1].p), UnsafePointer(rgb[2].p)); if let h = hsv { c.H = prof.H; c.S = prof.S; c.V = prof.V; c.srgb = prof.srgb ? 1 : 0; c.hsv = UnsafePointer(h.p) }
    if let l = look { c.N = Int32(l.n); c.gamma = Int32(l.gamma); c.gamut = Int32(l.gamut); c.amount = Float(amount); put(to, \.to); put(from, \.from); c.lut = UnsafePointer(l.lut.p) }; c.sat = Float(sat); c.fin = finish.map { UnsafePointer($0.p) }; return withExtendedLifetime(self) { withUnsafePointer(to: &c, f) } } }
/// a picture in camera colour, half-float RGBA
/// how often each brightness occurs: 256 each for red, green, blue and brightness. low, high: how much of the picture is pure black or white in each colour, 0..1
struct Histogram: Equatable { var bins = [Float](repeating: 0, count: 1024), low = [0.0, 0, 0], high = [0.0, 0, 0]
  static func of(_ im: Pic, _ plan: Plan, _ b: [Double], space: Space) -> Histogram? {
    var n = [UInt32](repeating: 0, count: 1024), c = [UInt32](repeating: 0, count: 6); let m = space.matrix.map(Float.init), crop = b.map(Float.init)
    let all = plan.with { nr_histogram($0, im.p, Int32(im.w), Int32(im.h), crop, m, space.curve, &n, &c) }; guard all > 0 else { return nil }
    var h = Histogram(); h.bins = n.map { Float($0) / Float(all) }; h.low = c[0..<3].map { Double($0) / Double(all) }; h.high = c[3..<6].map { Double($0) / Double(all) }; return h } }
final class Pic { let p: UnsafeMutablePointer<UInt16>, w: Int, h: Int; init(take p: UnsafeMutablePointer<UInt16>, _ w: Int, _ h: Int) { self.p = p; self.w = w; self.h = h }; var bytes: Int { w * h * 8 }; func writeCache(to url: URL) throws {
    // The picture owns this allocation. Borrow it only for this synchronous write.
    try withExtendedLifetime(self) {
      try Data(bytesNoCopy: p, count: bytes, deallocator: .none).write(to: url, options: .atomic)
    }
  }; deinit { free(p) }
  convenience init?(_ d: Data, _ w: Int, _ h: Int) { guard w > 0, h > 0, w <= 65535, h <= 65535, d.count == w * h * 8, let p = malloc(d.count) else { return nil }; d.copyBytes(to: UnsafeMutableRawBufferPointer(start: p, count: d.count)); self.init(take: p.assumingMemoryBound(to: UInt16.self), w, h) } }
struct Pixels { let w: Int, h: Int, a: Data }
func box(_ s: Obj) -> [Double] {
  let b = [num(s, "CropLeft"), num(s, "CropTop"), num(s, "CropRight", 1), num(s, "CropBottom", 1)]
  guard b.allSatisfy({ $0.isFinite }) else { return [0, 0, 1, 1] }
  let c = b.map { min(1, max(0, $0)) }
  return c[0] < c[2] && c[1] < c[3] ? c : [0, 0, 1, 1]
}
/// crop, average down to fit `size`, develop, convert. stride 3 or 4 bytes per pixel
func render(_ im: Pic, _ plan: Plan, _ b: [Double], size: (Int, Int)?, space: Space, stride: Int = 3) -> Pixels { let x0 = min(im.w - 1, Int(b[0] * Double(im.w))), y0 = min(im.h - 1, Int(b[1] * Double(im.h))), cw = max(1, Int(b[2] * Double(im.w)) - x0), ch = max(1, Int(b[3] * Double(im.h)) - y0), f = size.map { min(1, Double($0.0) / Double(cw), Double($0.1) / Double(ch)) } ?? 1, W = max(1, Int((Double(cw) * f + 0.5).rounded(.down))), H = max(1, Int((Double(ch) * f + 0.5).rounded(.down)))
  let t = UnsafeMutablePointer<Float>.allocate(capacity: W * H * 3); defer { t.deallocate() }; nr_cut(im.p, Int32(im.w), Int32(im.h), Int32(x0), Int32(y0), Int32(cw), Int32(ch), Int32(W), Int32(H), t)
  if let f = plan.finish ?? plan.light(im.p, im.w, im.h, b) { let at = [Float(x0) / Float(im.w), Float(y0) / Float(im.h), Float(x0 + cw) / Float(im.w), Float(y0 + ch) / Float(im.h)]; nr_finish_part(f.p, t, Int32(W), Int32(H), at) }
  plan.with { nr_render($0, t, t, W * H) }
  var o = Data(count: W * H * stride); let m = space.matrix.map(Float.init); o.withUnsafeMutableBytes { nr_space(t, W * H, space == .proPhoto ? nil : m, space.curve, 8, Int32(stride), $0.baseAddress!) }; return Pixels(w: W, h: H, a: o) }
/// Fold the plug-in's whole-picture mask into the main channel curves, so every Lightroom version shows it
func mergeCurves(_ s: Obj) -> Obj { let M = s["MaskGroupBasedCorrections"]?.array ?? []; if M.isEmpty || !M.allSatisfy(wholeImage) || M.contains(where: { !$0["MainCurve"].isNull }) { return s }; var r = s; r["MaskGroupBasedCorrections"] = .arr([]); let ch = channels(s)
  for (c, k) in RGB.enumerated() { let f = { (x: Double) in ch[c].reduce(x / 255) { $1.at($0) } * 255 }, q = flat(s["ToneCurvePV2012" + k] ?? .null), p0 = q.isEmpty ? [0, 0, 255, 255] : q, lo = p0[0], hi = p0[p0.count - 2], round = { (v: Double) in (v + 0.5).rounded(.down) }; var xs = [lo, hi]
    while xs.count < 16 { let t = pointCurve(xs.flatMap { [$0, round(f($0))] }); var e = 0.0, b = 0.0, x = lo; while x <= hi { if !xs.contains(x) { let d = abs(t.at(x / 255) * 255 - f(x)); if d > e { e = d; b = x } }; x += 1 }; if e < 0.6 { break }; xs = (xs + [b]).sorted() }
    r["ToneCurvePV2012" + k] = .arr(xs.flatMap { [.num($0), .num(round(f($0)))] }) }; return r }
