// The picture on the screen, drawn by the phone's graphics chip: every slider move redraws the whole photo in one pass.
// Zero per-frame buffer allocations, cached 1D/3D LUTs, triple-buffered 120 Hz ProMotion, direct GPU raw shrink & demosaic.
import MetalKit
import SwiftUI
private let shader = """
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; float2 uv; };
vertex V vs(uint i [[vertex_id]], constant float *u [[buffer(0)]]) { float2 q = float2(i & 1, i >> 1); V o; o.p = float4(u[0] + u[2] * q.x, u[1] + u[3] * q.y, 0, 1); float2 a = float2(u[8] * q.x + u[9] * q.y, u[10] * q.x + u[11] * q.y) + float2(u[12], u[13]); o.uv = mix(float2(u[4], u[5]), float2(u[6], u[7]), a); return o; }
static float3 E(float3 x) { return select(1.055 * pow(max(x, 1e-9), 1. / 2.4) - .055, 12.92 * x, x <= .0031308); }
static float3 L(float3 x) { return select(pow((x + .055) / 1.055, 2.4), x / 12.92, x <= .04045); }
static float T(constant float *t, int k, float x) { x = clamp(x, 0., 1.) * 4096; int i = int(x); constant float *a = t + k * 4098; return a[i] + (a[i + 1] - a[i]) * (x - i); }
static float3 tone(constant float *t, int k, float3 c) { float a = max3(c.r, c.g, c.b), b = min3(c.r, c.g, c.b), d = a - b, fa = T(t, k, a), fb = T(t, k, b); return fb + (c - b) * (d > 1e-7 ? (fa - fb) / d : 0); }
static float3 E_romm(float3 x) { return select(pow(max(x, 1e-9), 1 / 1.8), 16 * max(x, 0.), x < (1. / 512.)); }
static float3 L_romm(float3 x) { return select(pow(max(x, 1e-9), 1.8), max(x, 0.) / 16., x < (16. / 512.)); }
static float3 ge(float3 x, int g) { return g == 0 ? x : g == 2 ? E_romm(x) : g == 3 ? pow(x, 1 / 2.2) : E(x); }
static float3 gd(float3 x, int g) { return g == 0 ? x : g == 2 ? L_romm(x) : g == 3 ? pow(x, 2.2) : L(x); }
static float3 m3(constant float *m, float3 v) { return float3(m[0] * v.x + m[1] * v.y + m[2] * v.z, m[3] * v.x + m[4] * v.y + m[5] * v.z, m[6] * v.x + m[7] * v.y + m[8] * v.z); }
// Light and detail tools, the same sums as in render.c: they change the light through the film before the colour table
static float lg(float3 c) { return log2(max(dot(c, float3(.3, .6, .1)), 1e-4)); }
/* what one pixel differs from the pixels around it; r: how far to look, in pixels of the full-size file; one: such a pixel in the texture. y: how much of a contour is here */
static float2 around(texture2d<float> raw, sampler s, float2 uv, float3 gain, float c, float r, float2 one, float b0) {
  float a = r, b = r * .5; if (r >= 2) { a = floor(r + .5); b = floor(b + .5); }
  float v[3][3], sum = 0;
  for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { float2 o = float2(i, j); float w = (i ? 1 : 2) * (j ? 1 : 2);
    v[j + 1][i + 1] = lg(raw.sample(s, uv + o * a * one, bias(b0)).rgb * gain); sum += w * (v[j + 1][i + 1] + (i || j ? lg(raw.sample(s, uv + o * b * one, bias(b0)).rgb * gain) : c)); }
  float hf = c - sum / 32, gx = (v[0][2] + v[1][2] + v[2][2] - v[0][0] - v[1][0] - v[2][0]) / 3, gy = (v[2][0] + v[2][1] + v[2][2] - v[0][0] - v[0][1] - v[0][2]) / 3;
  return float2(hf / (1 + abs(hf) * 1.6), smoothstep(FLAT, CONTOUR, sqrt(gx * gx + gy * gy))); }
fragment float4 fs(V in [[stage_in]], constant float *u [[buffer(0)]], constant float *t [[buffer(1)]], texture2d<float> raw [[texture(0)]], texture3d<float> hsv [[texture(1)]], texture3d<float> lut [[texture(2)]], texture2d<float> light [[texture(3)]], texture2d<float> base [[texture(4)]]) {
  constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge), hs(filter::linear, s_address::clamp_to_edge, t_address::repeat, r_address::clamp_to_edge), ls(filter::linear, address::clamp_to_edge);
  float3 sampled = raw.sample(s, in.uv, bias(u[15])).rgb * float3(u[68], u[69], u[70]);
  if (u[71] > 0) {
    float2 q = (in.uv - float2(u[84], u[85])) / float2(u[86], u[87]), one = float2(u[82], u[83]); float3 grey = float3(u[74], u[75], u[76]), gain = float3(u[26], u[30], u[34]), film = float3(u[68], u[69], u[70]) * gain; float L = lg(sampled * gain), d = 0;
    if (one.x > 0 && u[80] != 0) { float2 h = around(raw, s, in.uv, film, L, u[88], one, u[15]); d += 2.2 * u[80] * h.x * h.y; }
    if (one.x > 0 && (u[81] != 0 || u[90] != 0)) { float2 h = around(raw, s, in.uv, film, L, CLUMP, one, u[15]); float a = (u[81] > 0 ? 1.2 : .95) * u[81] - u[90] * THIN * smoothstep(DENSE, CLEAR, L - h.x); d += max(a, -.95) * h.x * (1 - h.y); }
    if (u[73] > 0) { float2 ab = base.sample(ls, q).rg; float B = ab.x * L + ab.y, e = L - B; d += (u[77] > 0 ? .8 : .65) * u[77] * e / (1 + abs(e) * .8) - .5 * u[78] * (B - u[79]); }
    float3 l = u[72] > 0 ? light.sample(ls, q).rgb : float3(0); sampled *= exp2(l + d * grey);
  }
  float3 c = clamp(m3(u + 26, min(sampled, float3(u[16], u[17], u[18]))) * u[14], 0., 1.);
  if (u[25] >= 0 && u[25] != 1) { float3 y3 = float3(.28804, .711874, .000086); float y = dot(c, y3); c = max(y + clamp(u[25] * (c - y), y3 - 1., 1. - y3), 0.); }
  if (u[62] > 0) { float X = max3(c.r, c.g, c.b), d = X - min3(c.r, c.g, c.b), h = d > 0 ? (X == c.r ? (c.g - c.b) / d : X == c.g ? 2 + (c.b - c.r) / d : 4 + (c.r - c.g) / d) : 0; if (h < 0) h += 6; float S = X > 0 ? d / X : 0, v = u[63] > 0 ? E(float3(X)).r : X; float3 D = float3(u[22], u[23], u[24]);
    float3 q = hsv.sample(hs, float3((S * (D.x - 1) + .5) / D.x, h / 6 + .5 / D.y, (v * (D.z - 1) + .5) / D.z)).rgb; h = fmod(h + q.r / 60 + 6, 6); S = clamp(S * q.g, 0., 1.); v = clamp(v * q.b, 0., 1.); if (u[63] > 0) v = L(float3(v)).r; float3 k = clamp(abs(fmod(h + float3(0, 4, 2), 6) - 3) - 1, 0., 1.); c = v * mix(float3(1), k, S); }
  if (u[67] > 0) c = tone(t, 0, c); c = E(c); if (u[65] > 0) c = tone(t, 1, c); c = float3(T(t, 2, c.r), T(t, 3, c.g), T(t, 4, c.b)); if (u[25] < 0) c = E(float3(dot(L(c), float3(.28804, .711874, .000086))));
  if (u[64] > 0) { int g = int(u[66]); float N = u[21]; float3 v = m3(u + 44, L(c)), q = clamp(v, 0., 1.), i = ge(q, g), r = lut.sample(ls, (i.bgr * (N - 1) + .5) / N).rgb, y = gd(clamp(i + u[19] * (r - i), 0., 1.), g); c = E(clamp(m3(u + 53, y + u[20] * (v - q)), 0., 1.)); }
  float3 end = E(clamp(m3(u + 35, L(c)), 0., 1.));
  if (u[89] > 0) { if (max3(end.r, end.g, end.b) > .9979) end = float3(1, .16, .12); else if (max3(end.r, end.g, end.b) < .0021) end = float3(.15, .35, 1); } // what has no detail left
  return float4(end, 1); }
"""
final class GPU { static let shared = GPU(); let dev: MTLDevice, queue: MTLCommandQueue, format: MTLPixelFormat
  // Use the GPU family independently of the window size or device name.
  let budget: DeviceBudget
  var conservative: Bool { budget.conservative }
  private let screen: MTLRenderPipelineState, memory: MTLRenderPipelineState
  private let lock = NSLock()
  private var pics: [(id: String, t: MTLTexture, scale: SIMD3<Float>, inset: CGRect, level: Int)] = []
  private var cubes: [(id: ObjectIdentifier, t: MTLTexture, keep: AnyObject)] = []
  private var curveCache: [(id: ObjectIdentifier, b: MTLBuffer, keep: AnyObject)] = []
  private var none: MTLTexture!
  private(set) var frames = 0
  private var lastFrameT = 0.0
  private(set) var frameIntervals: [Double] = []

  private init?() { guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }; dev = d; budget = DeviceBudget(conservative: ProcessInfo.processInfo.physicalMemory < 5_000_000_000 || !d.supportsFamily(.apple5)); queue = q; format = .bgr10a2Unorm; do { let l = try d.makeLibrary(source: shader.replacingOccurrences(of: "FLAT, CONTOUR", with: "\(NR_FLAT), \(NR_CONTOUR)").replacingOccurrences(of: "CLUMP", with: "\(NR_CLUMP)").replacingOccurrences(of: "THIN * smoothstep(DENSE, CLEAR", with: "\(NR_THIN) * smoothstep(\(NR_THIN_DENSE), \(NR_THIN_CLEAR)"), options: nil); func pipe(_ f: MTLPixelFormat) throws -> MTLRenderPipelineState { let p = MTLRenderPipelineDescriptor(); p.vertexFunction = l.makeFunction(name: "vs"); p.fragmentFunction = l.makeFunction(name: "fs"); p.colorAttachments[0].pixelFormat = f; return try d.makeRenderPipelineState(descriptor: p) }; screen = try pipe(format); memory = try pipe(.rgba8Unorm) } catch { NSLog("Negatives: \(error)"); return nil }; none = cube([0, 0, 0], 1, 1, 1) }

  private func cube(_ f: UnsafeBufferPointer<Float>, _ w: Int, _ h: Int, _ d: Int) -> MTLTexture? { let k = MTLTextureDescriptor(); k.textureType = .type3D; let whole = !f.contains { !($0 >= 0 && $0 <= 1) }; k.pixelFormat = whole ? .rgba16Unorm : .rgba16Float; /* half floats have only 2048 steps between a half and one */ k.width = w; k.height = h; k.depth = d; guard let t = dev.makeTexture(descriptor: k) else { return nil }; var a = [UInt16](repeating: whole ? 65535 : Float16(1).bitPattern, count: w * h * d * 4); for i in 0..<(w * h * d) { for c in 0..<3 { let v = f[3 * i + c]; a[4 * i + c] = whole ? UInt16(v * 65535 + 0.5) : Float16(v).bitPattern } }; t.replace(region: MTLRegionMake3D(0, 0, 0, w, h, d), mipmapLevel: 0, slice: 0, withBytes: a, bytesPerRow: w * 8, bytesPerImage: w * h * 8); return t }
  private func cube(_ a: [Float], _ w: Int, _ h: Int, _ d: Int) -> MTLTexture? { a.withUnsafeBufferPointer { cube($0, w, h, d) } }
  private func cached(_ o: Cube, _ w: Int, _ h: Int, _ d: Int) -> MTLTexture {
    lock.lock(); defer { lock.unlock() }
    let k = ObjectIdentifier(o)
    if let c = cubes.first(where: { $0.id == k }) { return c.t }
    let t = cube(UnsafeBufferPointer(start: o.p, count: o.n), w, h, d) ?? none!
    cubes.append((k, t, o)); while cubes.count > 16 || cubes.count > 1 && cubes.reduce(0, { $0 + $1.t.width * $1.t.height * $1.t.depth }) > 1_200_000 { cubes.removeFirst() } // the tables for files are large: only the last one stays
    return t }

  /// Shared 3D LUT textures for both screen renderer and GPUPipeline compute shaders
  func lutTextures(_ p: Plan) -> (hsv: MTLTexture, lut: MTLTexture) {
    let f = p.prof
    let hsvT = p.hsv.map { cached($0, Int(f.S), Int(f.H), Int(f.V)) } ?? none!
    let lutT = p.look.map { cached($0.lut, $0.n, $0.n, $0.n) } ?? none!
    return (hsvT, lutT) }

  /// show in colour what is pure black or white
  var clipping = false
  private lazy var blank: MTLTexture = { let k = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false); return dev.makeTexture(descriptor: k)! }()
  private var maps: [(id: ObjectIdentifier, light: MTLTexture?, base: MTLTexture?, keep: Finish)] = []
  private func finishTextures(_ f: Finish) -> (light: MTLTexture?, base: MTLTexture?) {
    lock.lock(); defer { lock.unlock() }
    let k = ObjectIdentifier(f)
    if let hit = maps.first(where: { $0.id == k }) { return (hit.light, hit.base) }
    func flat(_ v: UnsafeMutablePointer<Float>?, _ w: Int32, _ h: Int32, _ n: Int) -> MTLTexture? {
      guard let v, w > 0, h > 0 else { return nil }
      let w = Int(w), h = Int(h), k = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
      guard let t = dev.makeTexture(descriptor: k) else { return nil }
      var a = [Float16](repeating: 0, count: w * h * 4); for i in 0..<(w * h) { for c in 0..<n { a[4 * i + c] = Float16(v[n * i + c]) } }
      t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: a, bytesPerRow: w * 8); return t
    }
    let q = f.p.pointee, made = (flat(q.light, q.w, q.h, 3), flat(q.base, q.bw, q.bh, 2))
    maps.append((k, made.0, made.1, f)); if maps.count > 4 { maps.removeFirst() }
    return made
  }

  /// Cached 5x4098 1D curve buffer keyed by Plan identity: ZERO per-frame allocation at 120 Hz!
  func curveBuffer(_ p: Plan) -> MTLBuffer? {
    lock.lock(); defer { lock.unlock() }
    let k = ObjectIdentifier(p)
    if let hit = curveCache.first(where: { $0.id == k }) { return hit.b }
    let n = 4098
    guard let b = dev.makeBuffer(length: 5 * n * 4, options: .storageModeShared) else { return nil }
    let q = b.contents().assumingMemoryBound(to: Float.self)
    for (i, t) in [p.curve, p.main, p.rgb[0], p.rgb[1], p.rgb[2]].enumerated() {
      if let t { (q + i * n).update(from: t.p, count: n) }
    }
    curveCache.append((k, b, p)); if curveCache.count > 16 { curveCache.removeFirst() }
    return b }

  func size(_ id: String) -> Int { lock.lock(); defer { lock.unlock() }; return pics.first { $0.id == id }.map { max($0.t.width, $0.t.height) } ?? 0 }
  func level(_ id: String) -> Int {
    lock.lock(); defer { lock.unlock() }
    return pics.first { $0.id == id }?.level ?? 0
  }
  // Only a full sensor texture has the same coordinates and precision as export.
  private var made: (id: String, quality: Int32)?   // how the one full sensor texture was made
  func fullQuality(_ id: String) -> Int32? { lock.lock(); defer { lock.unlock() }; return made?.id == id ? made?.quality : nil }
  // The dust and hairs that were left out of the larger texture of each photo.
  private var healed: [String: String] = [:]
  func marks(_ id: String) -> String { lock.lock(); defer { lock.unlock() }; return healed[id] ?? "" }
  func fullSensor(_ id: String, _ quality: Int32, marks: String) -> (tex: MTLTexture, scale: SIMD3<Float>)? {
    lock.lock(); defer { lock.unlock() }
    guard (healed[id] ?? "") == marks else { return nil }
    // a normal camera has one way only, except for film
    guard made?.id == id, made?.quality == quality || (made!.quality < NR_FILM && quality < NR_FILM), let x = pics.first(where: { $0.id == id && $0.level == 3 && $0.t.pixelFormat == .rgba16Unorm }) else { return nil }
    return (x.t, x.scale)
  }
  func drop(_ id: String) { lock.lock(); defer { lock.unlock() }; pics.removeAll { $0.id == id } }
  func trim() { lock.lock(); defer { lock.unlock() }; pics = pics.suffix(2).filter { $0.level < 3 }; curveCache.removeAll(); cubes.removeAll() }
  func resetFrameStats() { lastFrameT = 0; frameIntervals.removeAll(keepingCapacity: true) }

  /// make a texture off the main thread, then hand it over with take()
  func texture(_ m: Pic) -> MTLTexture? { let k = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: m.w, height: m.h, mipmapped: true); guard let t = dev.makeTexture(descriptor: k) else { return nil }; t.replace(region: MTLRegionMake2D(0, 0, m.w, m.h), mipmapLevel: 0, withBytes: m.p, bytesPerRow: m.w * 8); if t.mipmapLevelCount > 1 { guard let b = queue.makeCommandBuffer(), let e = b.makeBlitCommandEncoder() else { return nil }; e.generateMipmaps(for: t); e.endEncoding(); b.commit(); b.waitUntilCompleted(); guard b.status == .completed else { return nil } }; return t }
  func take(_ id: String, _ t: MTLTexture, level: Int, scale: SIMD3<Float> = SIMD3<Float>(1, 1, 1), inset: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1), quality: Int32 = 0, marks: String = "") {
    lock.lock(); defer { lock.unlock() }
    let other = level == 2 && (healed[id] ?? "") != marks
    guard !pics.contains(where: { $0.id == id && ($0.level > level || ($0.level == level && level != 3 && !other)) }) else { return }
    if level >= 2 { healed[id] = marks.isEmpty ? nil : marks }
    if level == 3 { made = (id, quality) }
    pics.removeAll { $0.id == id || (level == 3 && $0.level == 3) }
    pics.append((id, t, scale, inset, level))
    // One full sensor plus a bounded preview cache, including portrait textures.
    var bytes = pics.reduce(0) { $0 + ($1.level == 3 ? 0 : $1.t.allocatedSize) }
    while pics.count > 1 && (pics.count > 12 || bytes > budget.previewBytes) {
      // Neighbour prefetch must not evict the zoomed full sensor.
      guard let i = pics.firstIndex(where: { $0.level != 3 }), i < pics.count - 1 else { break }
      bytes -= pics.remove(at: i).t.allocatedSize
    }
  }

  static let turns: [[Float]] = [[1, 0, 0, 1, 0, 0], [0, 1, -1, 0, 0, 1], [-1, 0, 0, -1, 1, 1], [0, -1, 1, 0, 1, 0]]
  /// rect: where the picture goes, in 0..1 of the target from the top left
  private func encode(_ e: MTLRenderCommandEncoder, _ tex: MTLTexture, _ scale: SIMD3<Float>, _ inset: CGRect, _ p: Plan, _ src: CGRect, _ rot: Int, _ rect: CGRect, _ sp: Space, framing: Framing = Framing(), aspect: Double = 1) {
    let eff = CGRect(x: inset.minX + src.minX * inset.width, y: inset.minY + src.minY * inset.height, width: src.width * inset.width, height: src.height * inset.height)
    var u = [Float](repeating: 0, count: 91)
    func put(_ i: Int, _ a: [Double]) { for (k, v) in a.enumerated() { u[i + k] = Float(v) } }
    put(0, [2 * rect.minX - 1, 1 - 2 * rect.minY, 2 * rect.width, -2 * rect.height])
    put(4, [eff.minX, eff.minY, eff.maxX, eff.maxY])
    let t = GPU.turns[rot & 3]
    if framing == Framing() {
      u.replaceSubrange(8..<14, with: t)
    } else {
      let map = framing.mapping(aspect: aspect)
      for row in 0...1 {
        let x = t[row * 2], y = t[row * 2 + 1]
        let a = x * Float(map.a) + y * Float(map.c)
        let b = x * Float(map.b) + y * Float(map.d)
        u[8 + 2 * row] = a
        u[9 + 2 * row] = b
        u[12 + row] = 0.5 * (1 - a - b)
      }
    }
    put(14, [p.e, -0.5]); put(16, p.n); u[19] = Float(p.amount); u[25] = Float(p.sat)
    put(26, p.M); put(35, sp.matrix); put(44, p.to); put(53, p.from)
    u[68] = scale.x; u[69] = scale.y; u[70] = scale.z
    let (hsvT, lutT) = lutTextures(p)
    let f = p.prof
    if p.hsv != nil { u[62] = 1; u[63] = f.srgb ? 1 : 0; put(22, [Double(f.S), Double(f.H), Double(f.V)]) }
    if let l = p.look { u[64] = 1; u[20] = l.gamut == 1 ? 1 : 0; u[21] = Float(l.n); u[66] = Float(l.gamma) }
    u[65] = p.main == nil ? 0 : 1; u[67] = p.curve == nil ? 0 : 1
    guard let b = curveBuffer(p) else { return }
    let maps = p.finish.map(finishTextures)
    if let f = p.finish {
      let q = f.p.pointee
      u[71] = 1; u[72] = q.light == nil ? 0 : 1; u[73] = q.base == nil ? 0 : 1; u[74] = q.grey.0; u[75] = q.grey.1; u[76] = q.grey.2
      u[77] = q.clarity; u[78] = q.mask; u[79] = q.middle; u[80] = q.sharp; u[81] = q.grain; u[90] = q.even; u[88] = q.radius
      put(84, [inset.minX, inset.minY, inset.width, inset.height])
      if f.across > 0 { u[82] = Float(inset.width / f.across); u[83] = u[82] * Float(tex.width) / Float(max(1, tex.height)) }
    }
    u[89] = clipping ? 1 : 0
    e.setFragmentTexture(maps?.light ?? blank, index: 3); e.setFragmentTexture(maps?.base ?? blank, index: 4)
    e.setFragmentTexture(hsvT, index: 1); e.setFragmentTexture(lutT, index: 2)
    e.setVertexBytes(u, length: u.count * 4, index: 0); e.setFragmentBytes(u, length: u.count * 4, index: 0)
    e.setFragmentBuffer(b, offset: 0, index: 1); e.setFragmentTexture(tex, index: 0)
    e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4) }

  func draw(_ v: MTKView, _ id: String, _ p: Plan?, _ src: CGRect, _ rot: Int, _ rect: CGRect, framing: Framing, aspect: Double) {
    guard let r = v.currentRenderPassDescriptor, let d = v.currentDrawable, let b = queue.makeCommandBuffer(), let e = b.makeRenderCommandEncoder(descriptor: r) else { return }
    let hit: (id: String, t: MTLTexture, scale: SIMD3<Float>, inset: CGRect, level: Int)? = {
      lock.lock(); defer { lock.unlock() }
      if let i = pics.firstIndex(where: { $0.id == id }) { let x = pics.remove(at: i); pics.append(x); return x }
      return nil
    }()
    if let p, let x = hit {
      e.setRenderPipelineState(screen)
      encode(e, x.t, x.scale, x.inset, p, src, rot, rect, .p3, framing: framing, aspect: aspect)
      frames += 1
      let now = ms()
      if lastFrameT > 0 { let dt = now - lastFrameT; if dt < 200 { frameIntervals.append(dt); if frameIntervals.count > 512 { frameIntervals.removeFirst(128) } } }
      lastFrameT = now
    }
    e.endEncoding(); b.present(d); b.commit() }

  /// for the self-test: the same picture in memory, sRGB
  func read(_ m: Pic, _ p: Plan, _ w: Int, _ h: Int) -> [UInt8] { let k = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false); k.usage = [.renderTarget, .shaderRead]; k.storageMode = .shared; guard let t = dev.makeTexture(descriptor: k), let s = texture(m), let b = queue.makeCommandBuffer() else { return [] }; let r = MTLRenderPassDescriptor(); r.colorAttachments[0].texture = t; r.colorAttachments[0].loadAction = .clear; r.colorAttachments[0].storeAction = .store; guard let e = b.makeRenderCommandEncoder(descriptor: r) else { return [] }; e.setRenderPipelineState(memory); encode(e, s, SIMD3<Float>(1, 1, 1), CGRect(x: 0, y: 0, width: 1, height: 1), p, CGRect(x: 0, y: 0, width: 1, height: 1), 0, CGRect(x: 0, y: 0, width: 1, height: 1), .sRGB); e.endEncoding(); b.commit(); b.waitUntilCompleted(); var o = [UInt8](repeating: 0, count: w * h * 4); t.getBytes(&o, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0); return o } }

/// Zoom and position of the picture on the screen. z & o are @ObservationIgnored so 120 Hz pinch/pan NEVER invalidates SwiftUI view trees!
@Observable final class Viewport { static let shared = Viewport(); var sharp = 0; @ObservationIgnored var z = 1.0; @ObservationIgnored var o = CGPoint.zero; var size = CGSize.zero; var cropping = false; var draft: CGRect?; var adjustment = Framing()
  /// every picture that shows this part: two when a comparison is linked
  @ObservationIgnored let canvases = NSHashTable<Canvas>.weakObjects()
  /// the part of the photo that is shown, and where (points)
  func place(_ p: Photo) -> (src: CGRect, at: CGRect) { let src = draft ?? (cropping ? CGRect(x: 0, y: 0, width: 1, height: 1) : p.crop), pad = cropping ? 28.0 : 0; guard let h = p.shot, size.width > 2 * pad, size.height > 2 * pad else { return (src, .zero) }; let w = src.width * Double(h.w), k = src.height * Double(h.h), (iw, ih) = p.rot & 1 == 1 ? (k, w) : (w, k), f = min((size.width - 2 * pad) / iw, (size.height - 2 * pad) / ih) * z; return (src, CGRect(x: (size.width - iw * f) / 2 + o.x, y: (size.height - ih * f) / 2 + o.y, width: iw * f, height: ih * f)) }
  func reset() { z = 1; o = .zero; cropping = false; draft = nil; adjustment = Framing() }
  func framing(_ p: Photo) -> Framing {
    cropping ? (draft == nil ? Framing() : adjustment) : p.framing
  }
  func clamp(_ p: Photo) { if z <= 1 { z = 1; o = .zero; return }; let a = place(p).at, mx = max(0, (a.width - size.width) / 2), my = max(0, (a.height - size.height) / 2); o = CGPoint(x: min(mx, max(-mx, o.x)), y: min(my, max(-my, o.y))) }
  func zoom(_ p: Photo, _ at: CGPoint, _ f: Double) { let nz = min(12, max(1, z * f)), k = nz / z, x = at.x - size.width / 2, y = at.y - size.height / 2; o = CGPoint(x: x - (x - o.x) * k, y: y - (y - o.y) * k); z = nz; clamp(p) }
  /// how much of the picture's width (as it lies on the sensor) one point of the screen covers
  func perPoint(_ p: Photo) -> Double { let a = place(p), across = p.rot & 1 == 1 ? a.at.height : a.at.width; return across > 0 ? a.src.width / across : 0 }
  /// where a place on the sensor is on the screen; the other way round is Canvas.tap
  func toView(_ p: Photo, _ x: Double, _ y: Double, _ a: (src: CGRect, at: CGRect)) -> CGPoint {
    let s = Viewport.toScreen((x - a.src.minX) / a.src.width, (y - a.src.minY) / a.src.height, p.rot), m = framing(p).mapping(aspect: a.at.width / a.at.height)
    let u = s.x - 0.5, v = s.y - 0.5, det = m.a * m.d - m.b * m.c
    return CGPoint(x: a.at.minX + (0.5 + (m.d * u - m.b * v) / det) * a.at.width, y: a.at.minY + (0.5 + (m.a * v - m.c * u) / det) * a.at.height)
  }
  /// the place on the sensor under a point of the screen, 0..1, also a little outside the part that is shown
  func toPhoto(_ p: Photo, _ q: CGPoint) -> CGPoint {
    let (c, a) = place(p); guard a.width > 0, a.height > 0 else { return .zero }
    let t = framing(p).mapping(aspect: a.width / a.height).sample((q.x - a.minX) / a.width, (q.y - a.minY) / a.height), s = Viewport.toSensor(t.0, t.1, p.rot)
    return CGPoint(x: c.minX + s.x * c.width, y: c.minY + s.y * c.height)
  }
  static func toSensor(_ u: Double, _ v: Double, _ r: Int) -> CGPoint { [CGPoint(x: u, y: v), CGPoint(x: v, y: 1 - u), CGPoint(x: 1 - u, y: 1 - v), CGPoint(x: 1 - v, y: u)][r & 3] }
  static func toScreen(_ a: Double, _ b: Double, _ r: Int) -> CGPoint { [CGPoint(x: a, y: b), CGPoint(x: 1 - b, y: a), CGPoint(x: 1 - a, y: 1 - b), CGPoint(x: b, y: 1 - a)][r & 3] }
  static func turn(_ b: CGRect, _ r: Int, _ f: (Double, Double, Int) -> CGPoint) -> CGRect { let p = f(b.minX, b.minY, r), q = f(b.maxX, b.maxY, r); return CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y)) } }

struct Preview: UIViewRepresentable { let photo: Photo, view: Viewport; var bare = false; var tapped: ((CGPoint) -> Void)?; var swiped: ((Int) -> Void)?; var hold: ((Bool) -> Void)?; var dusting = false; var hairFrom: CGPoint?
  func makeUIView(context c: Context) -> Canvas { Canvas(photo, view) }
  func updateUIView(_ v: Canvas, context c: Context) { _ = (photo.rot, view.cropping, photo.shot?.id, view.size, photo.version, photo.framing, view.draft, view.adjustment); v.bare = bare; v.hold = hold; v.tapped = tapped; v.swiped = swiped; v.show(photo); v.dust(dusting, hairFrom); v.drawIfNeeded() } }

final class Canvas: MTKView, MTKViewDelegate, UIGestureRecognizerDelegate { private var photo: Photo; private let port: Viewport; var swiped: ((Int) -> Void)?, hold: ((Bool) -> Void)?, bare = false; private var asked: [String: Int] = [:]; private weak var pan: UIPanGestureRecognizer?; private var lastSig: DrawState?
  private weak var twice: UITapGestureRecognizer?
  /// while taps mean a place on the photo, two quick ones are two places and not a zoom
  var tapped: ((CGPoint) -> Void)? { didSet { twice?.isEnabled = tapped == nil } }
  private struct DrawState: Equatable {
    let id: String
    let version, rotation, level: Int
    let cropping, bare: Bool
    let size: CGSize
    let framing: Framing
    let draft: CGRect?
  }
  init(_ p: Photo, _ v: Viewport) { photo = p; port = v; super.init(frame: .zero, device: GPU.shared?.dev); colorPixelFormat = GPU.shared?.format ?? .bgra8Unorm
    if let ml = layer as? CAMetalLayer { ml.colorspace = CGColorSpace(name: CGColorSpace.displayP3); ml.maximumDrawableCount = 3; ml.presentsWithTransaction = false }
    clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1); isPaused = true; enableSetNeedsDisplay = false; delegate = self; presentsWithTransaction = false; preferredFramesPerSecond = 120; isMultipleTouchEnabled = true; isAccessibilityElement = true; accessibilityIdentifier = "preview"
    let a = UIPinchGestureRecognizer(target: self, action: #selector(pinch)), b = UIPanGestureRecognizer(target: self, action: #selector(drag)), d = UITapGestureRecognizer(target: self, action: #selector(double)), t = UITapGestureRecognizer(target: self, action: #selector(tap)), h = UILongPressGestureRecognizer(target: self, action: #selector(press)); h.minimumPressDuration = 0.35; d.numberOfTapsRequired = 2; t.require(toFail: d); for g in [a, b, d, t, h] { g.delegate = self; addGestureRecognizer(g) }; pan = b; twice = d
    v.canvases.add(self)
    NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: .redraw, object: nil) }
  /// after a zoom or a pan: this picture and the one linked to it
  private func moved() { drawNow(); for c in port.canvases.allObjects where c !== self { c.drawNow(); c.want() } }
  @objc private func redraw(_ notification: Notification) {
    if let changed = notification.object as? Photo {
      if changed === photo { drawIfNeeded() }
    } else {
      want()
      drawNow()
    }
  }
  required init(coder: NSCoder) { fatalError() }
  private func signature() -> DrawState {
    DrawState(id: photo.id, version: photo.version, rotation: photo.rot, level: GPU.shared?.level(photo.id) ?? 0,
              cropping: port.cropping, bare: bare, size: port.size, framing: port.framing(photo), draft: port.draft)
  }
  func drawIfNeeded() {
    let state = signature()
    if state != lastSig { drawNow(state) }
  }
  private func drawNow(_ state: DrawState? = nil) {
    guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
    lastSig = state ?? signature()
    draw()
  }
  func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { a.view === self && b.view === self }
  override func layoutSubviews() { super.layoutSubviews(); if port.size != bounds.size { let s = bounds.size; DispatchQueue.main.async { [self] in port.size = s; port.clamp(photo); drawNow() } } }
  // MARK: the dust tool: a ring around every mark
  private var dusting = false, hairFrom: CGPoint?
  private lazy var rings: CAShapeLayer = { let l = CAShapeLayer(); l.fillColor = nil; l.strokeColor = UIColor.white.cgColor; l.lineWidth = 1.5; l.shadowColor = UIColor.black.cgColor; l.shadowOpacity = 0.9; l.shadowRadius = 1.5; l.shadowOffset = .zero; l.actions = ["path": NSNull(), "hidden": NSNull()]; layer.addSublayer(l); return l }()
  func dust(_ on: Bool, _ from: CGPoint?) { if on != dusting || from != hairFrom { dusting = on; hairFrom = from; outline(port.place(photo)) } }
  private func outline(_ a: (src: CGRect, at: CGRect)) {
    guard dusting, a.at.width > 0, a.at.height > 0 else { if !dusting, layer.sublayers?.contains(where: { $0 is CAShapeLayer }) == true { rings.path = nil }; return }
    let path = CGMutablePath(), wide = 1 / max(1e-9, port.perPoint(photo))
    func ring(_ p: CGPoint, _ q: CGPoint, _ r: Double) {
      if p == q { path.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)); return }
      let line = CGMutablePath(); line.move(to: p); line.addLine(to: q)
      path.addPath(line.copy(strokingWithWidth: 2 * r, lineCap: .round, lineJoin: .round, miterLimit: 1))
    }
    for m in DustMarks(photo.s).list {
      let p = port.toView(photo, m.x, m.y, a); ring(p, m.x == m.x2 && m.y == m.y2 ? p : port.toView(photo, m.x2, m.y2, a), max(3, m.r * wide))
    }
    if let f = hairFrom { let p = port.toView(photo, f.x, f.y, a); ring(p, p, 5); ring(p, p, 1) }
    rings.path = path
  }
  func show(_ p: Photo) { let changed = (photo !== p); photo = p; accessibilityLabel = p.title; want(); if changed && !p.reference { prewarmNeighbors(p) } }

  /// Quietly pre-warm the next and previous photos' GPU textures so swiping across a roll is 0ms instant at 120 Hz
  private func prewarmNeighbors(_ p: Photo) {
    let system = ProcessInfo.processInfo
    guard !system.isLowPowerModeEnabled, system.thermalState != .critical, system.thermalState != .serious,
          let g = GPU.shared, let e = Model.shared.engine else { return }
    let list = p.roll.photos
    guard let idx = list.firstIndex(of: p) else { return }
    for d in [1, -1] where list.indices.contains(idx + d) {
      let q = list[idx + d]
      guard let qi = q.eid, g.size(q.id) == 0, asked[q.id] == nil else { continue }
      asked[q.id] = 1
      Task { @MainActor [weak self] in
        if let m = try? await e.small(qi), let t = await Task.detached(priority: .utility, operation: { g.texture(m) }).value {
          if !q.roll.gone && q.roll.photos.contains(q) { g.take(q.id, t, level: 1) }
        }
        self?.asked[q.id] = nil
        if self?.photo === q { self?.drawNow(); self?.want() }
      }
    }
  }

  /// Small picture first at once; then GPU-shrunk 2200px sharp; then GPU-demosaiced full-sensor texture on deep zoom (ZERO CPU bounce!)
  private func want() {
    let p = photo
    guard UIApplication.shared.applicationState != .background, p.reference || Model.shared.current === p,
          let g = GPU.shared, let e = Model.shared.engine, let i = p.eid else { return }
    guard asked[p.id] == nil else { return }
    let level = g.level(p.id)
    let need: Int, quality = fileQuality(p.s, best: false, clean: ExportOptions.load().clean, period: p.shot?.info.period ?? 6), marks = DustMarks.text(p.s)
    switch level {
    case 0: need = 1
    case 1: need = 2
    case 2 where g.marks(p.id) != marks: need = 2 // a spot was tapped away, or came back
    case 2:
      guard !p.reference, port.z > 1.2 else { return }
      let placement = port.place(p)
      let shown = max(placement.at.width, placement.at.height) * contentScaleFactor
      let crop = placement.src
      let span = max(crop.width * Double(p.shot!.w), crop.height * Double(p.shot!.h))
      let fraction = span / Double(max(1, p.shot!.w, p.shot!.h))
      guard shown > CGFloat(g.size(p.id)) * fraction else { return }
      need = 3
    default: // Scan Detail was changed, or the photo went to or from Film Lab 2
      guard !p.reference, let q = g.fullQuality(p.id), q != quality || g.marks(p.id) != marks else { return }; need = 3
    }
    asked[p.id] = need
    Task { @MainActor [weak self] in
      if need == 3 {
        try? await Task.sleep(nanoseconds: 180_000_000)
        if self?.photo != p || (level != 3 && (self?.port.z ?? 1) <= 1.2) { self?.asked[p.id] = nil; return }
      }
      if need == 3 && (marks != DustMarks.text(p.s) || quality != fileQuality(p.s, best: false, clean: ExportOptions.load().clean, period: p.shot?.info.period ?? 6)) {
        self?.asked[p.id] = nil; self?.want(); return
      }
      do {
        var tex: MTLTexture?, scale = SIMD3<Float>(1, 1, 1), inset = CGRect(x: 0, y: 0, width: 1, height: 1)
        if need == 1 {
          let m = try await e.small(i)
          tex = await Task.detached { g.texture(m) }.value
        } else if need == 2 {
          tex = (try? await e.raw.run(urgent: true) { () -> MTLTexture? in guard let gp = GPUPipeline.shared else { return nil }; return try e.withRawSensor(p.src.file, marks: marks) { s, _ in gp.shrinkTexture(s, maxLong: Int(Engine.BIG)) } }) ?? nil
          if tex == nil { let m = try await e.pixels(p.src, marks: marks); tex = await Task.detached { g.texture(m) }.value }
        } else {
          if quality < NR_CLEAN, let res = (try? await e.raw.run(urgent: true) { () -> (MTLTexture, SIMD3<Float>, CGRect)? in guard let gp = GPUPipeline.shared else { return nil }; return try e.withRawSensor(p.src.file, marks: marks) { s, info -> (MTLTexture, SIMD3<Float>, CGRect)? in
            guard let dm = gp.demosaicTexture(s, quality: quality, mipmapped: true) else { return nil }
            let ic = CGRect(x: Double(info.crop[0]) / Double(info.w), y: Double(info.crop[1]) / Double(info.h), width: Double(info.crop[2]) / Double(info.w), height: Double(info.crop[3]) / Double(info.h))
            return (dm.tex, dm.scale, ic)
          } }) ?? nil {
            tex = res.0; scale = res.1; inset = res.2
          }
          if quality >= NR_CLEAN, let gp = GPUPipeline.shared {
            let file = p.src.file
            let result = try await e.raw.run(urgent: true) {
              try e.withRaw(file, marks: marks) { h, _ -> (MTLTexture, SIMD3<Float>, CGRect) in
                var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]
                guard let px = nr_raw_full(h.h, quality, &w, &k, &sc),
                      let dm = gp.uploadDemosaiced(px, w: Int(w), h: Int(k), scale: sc, mipmapped: true)
                else { throw Fail("Could not preview scan repairs") }
                let c = h.info.crop
                return (dm.tex, dm.scale, CGRect(x: Double(c[0])/Double(w), y: Double(c[1])/Double(k),
                  width: Double(c[2])/Double(w), height: Double(c[3])/Double(k)))
              }
            }
            tex = result.0; scale = result.1; inset = result.2
          }
          if tex == nil { let m = try await e.full(p.src, quality: quality, marks: marks).0; tex = await Task.detached { g.texture(m) }.value }
        }
        self?.asked[p.id] = nil
        guard let tex else { throw Fail("Could not create the preview texture") }
        if self?.photo === p, p.reference || Model.shared.current === p, UIApplication.shared.applicationState != .background,
           !p.roll.gone, p.reference || p.roll.photos.contains(p) {
          g.take(p.id, tex, level: need, scale: scale, inset: inset, quality: quality, marks: marks)
          self?.port.sharp = tex.width
          self?.drawNow()
          self?.want()
        }
      } catch {
        self?.asked[p.id] = nil
        if p.failed == nil, !p.roll.gone { Model.shared.say(p.name + ": " + error.localizedDescription) }
      }
    }
  }

  func mtkView(_ v: MTKView, drawableSizeWillChange s: CGSize) { drawNow() }
  func draw(in v: MTKView) { guard UIApplication.shared.applicationState != .background, bounds.width > 0 else { return }; let a = port.place(photo), W = bounds.width, H = bounds.height; GPU.shared?.draw(self, photo.id, bare ? photo.shot.map { Plan($0.profile, $0.neutral, photo.s.only(["WhiteBalance", "Temperature", "Tint"]), nil) } : Model.shared.plan(photo), a.src, photo.rot, CGRect(x: a.at.minX / W, y: a.at.minY / H, width: a.at.width / W, height: a.at.height / H), framing: port.framing(photo), aspect: a.at.width / max(1, a.at.height)); outline(a); if port.z > 1.2 || lastSig?.level == 0 || lastSig?.level == 3 || (lastSig?.level == 2 && GPU.shared?.marks(photo.id) != DustMarks.text(photo.s)) { want() } }
  @objc private func pinch(_ g: UIPinchGestureRecognizer) { if port.cropping { return }; port.zoom(photo, g.location(in: self), g.scale); g.scale = 1; moved() }
  @objc private func drag(_ g: UIPanGestureRecognizer) { if port.cropping { return }; let t = g.translation(in: self); if port.z > 1 || g.numberOfTouches > 1 { port.o.x += t.x; port.o.y += t.y; g.setTranslation(.zero, in: self); port.clamp(photo); moved() } else if g.state == .ended, abs(t.x) > 50, abs(t.x) > 1.5 * abs(t.y) { swiped?(t.x < 0 ? 1 : -1) } }
  @objc private func double(_ g: UITapGestureRecognizer) { if port.cropping || tapped != nil { return }; let at = g.location(in: self), from = port.z, to = from > 1 ? 1 : 3.0; animate(from, to, at) }
  private func animate(_ a: Double, _ b: Double, _ at: CGPoint) { let t0 = CACurrentMediaTime(); let l = Link { [weak self] in guard let self else { return false }; let k = min(1, (CACurrentMediaTime() - t0) / 0.22), e = 1 - pow(1 - k, 3), z = a + (b - a) * e; port.zoom(photo, at, z / port.z); moved(); return k < 1 }; l.start() }
  /// hold to see the negative
  @objc private func press(_ g: UILongPressGestureRecognizer) { if port.cropping || tapped != nil { return }; if g.state == .began { hold?(true) } else if g.state == .ended || g.state == .cancelled { hold?(false) } }
  @objc private func tap(_ g: UITapGestureRecognizer) { let q = g.location(in: self), a = port.place(photo).at; if let f = tapped, a.contains(q) { f(port.toPhoto(photo, q)) } } }
/// calls a function for every screen refresh until it returns false
final class Link { private let f: () -> Bool; private var l: CADisplayLink?; init(_ f: @escaping () -> Bool) { self.f = f }; func start() { l = CADisplayLink(target: self, selector: #selector(go)); l?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120); l?.add(to: .main, forMode: .common) }; @objc private func go() { if !f() { l?.invalidate() } } }
