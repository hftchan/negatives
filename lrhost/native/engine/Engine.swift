// Runs the plug-in: its Lua on one thread, raw files and ImageMagick on others. Everything public is called from the main thread and answers there.
import Foundation
enum Event { case error(String), toast(String), progress(String), busy(Bool), select(Int), open(String), ask(J), window(J), update([J]), closeWindow, settings(Int, Obj), allow(Int, String) }
struct Shot { let id: Int, info: Info, profile: Profile, neutral: [Double], rot: Int, w: Int, h: Int, thumb: Pic?; /* white balance as shot: temperature, tint */ var wb = [0.0, 0] }
/// where a photo's file and the small pictures made from it are
struct Source: Hashable { let file: String, cache: String; var name: String { (file as NSString).lastPathComponent } }
struct ExportNames {
  private var used = Set<String>()
  private var next = [String: Int]()
  mutating func reserve(_ stem: String, extension ext: String) -> String {
    let key = stem.lowercased()
    var index = next[key] ?? 1
    while true {
      let name = stem + (index == 1 ? "" : " (\(index))") + "." + ext
      index += 1
      if used.insert(name.lowercased()).inserted {
        next[key] = index
        return name
      }
    }
  }
}
let FULL: Obj = ["CropLeft": 0, "CropRight": 1, "CropTop": 0, "CropBottom": 1]
func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")) ?? s }
/// a reply of the mini PC, or the kept copy of it
struct Reply { let code: Int, data: Data; init(_ r: NRReply) { code = Int(r.code); data = r.p.map { Data(bytesNoCopy: $0, count: r.n, deallocator: .free) } ?? Data() }; static func get(_ p: String) -> Reply { Reply(nr_net_get(p)) }; static func post(_ p: String, _ b: Data) -> Reply { b.withUnsafeBytes { Reply(nr_net_post(p, $0.bindMemory(to: CChar.self).baseAddress, b.count)) } } }
func sensorByteCount(_ sensor: NRSensor) -> Int? {
  let w = Int(sensor.w), h = Int(sensor.h), pitch = Int(sensor.pitch)
  guard w > 0, h > 0, pitch >= w, sensor.base_offset >= 0, sensor.base_bytes >= sensor.base_offset else { return nil }
  let bytes = ((h - 1) * pitch + w) * MemoryLayout<UInt16>.stride
  return bytes <= sensor.base_bytes - sensor.base_offset ? bytes : nil
}
private weak var running: Engine?
private func hostCall(_ op: UnsafePointer<CChar>?, _ a: UnsafePointer<CChar>?, _ b: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { running?.host(String(cString: op!), a.map { String(cString: $0) } ?? "", b.map { String(cString: $0) } ?? "").flatMap { strdup($0) } }
private func normCam(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) || $0.value == 43 }) }
private func fnv64(_ d: Data) -> String { var h: UInt64 = 1469598103934665603; d.withUnsafeBytes { for b in $0 { h = (h ^ UInt64(b)) &* 1099511628211 } }; return String(format: "%016llx", h) }

final class Engine { static let BIG: Int32 = 2200, SMALL: Int32 = 1100, THUMB: Int32 = 480, CV = 3
  final class Photo { let name: String, src: Source, info: Info, prof: Profile, neutral: [Double]; var small: Pic?, settings = Obj(), rot: Int, gone = false; init(_ s: Source, _ i: Info, _ p: Profile, _ n: [Double], _ r: Int) { name = s.name; src = s; info = i; prof = p; neutral = n; rot = r } }
  private enum LookState { case loading, none, some(Look) }
  private final class CachedRaw { let path: String, h: OpaquePointer, info: Info, j: J; let lock = NSLock(); init(_ path: String, _ h: OpaquePointer, _ info: Info, _ j: J) { self.path = path; self.h = h; self.info = info; self.j = j }; deinit { nr_raw_close(h) } }
  let lua = Workers("plug-in", 1, .userInteractive), raw: Workers, net = Workers("net", 2), io = Workers("io", 1, .utility), magick: Magick; let data: String, root: String; let event: (Event) -> Void
  private var photos: [Photo] = [], looks: [String: LookState] = [:], runs: [String: String?] = [:], http: [String: String] = [:], hid = 0, fails: [Int: String] = [:], used: [Int] = [], loading = Set<Int>(), waiters: [Int: [() -> Void]] = [:], lookWaiters: [String: [() -> Void]] = [:], seen: [String: String]?, presets = "{}", machine = "", prefs = "{}", icc = Data()
  private let filmScans = Locked([String: NFScan]())
  private let dcps = Locked([String: Profile]()), asks = Locked([Int: (Bool) -> Void]())
  private final class RawLoad {
    let ready = DispatchGroup()
    var result: Result<CachedRaw, Error>!
    init() { ready.enter() }
  }
  private let rawLRU = Locked((ready: [CachedRaw](), pending: [String: RawLoad]()))
  // Cache keys include the query. v2 keeps "+" models distinct. Existing
  // offline installations can still use their previous pack until next sync.
  static let packPath = "/dcp-pack?v=2"
  static var hasPack: Bool { nr_net_cached(packPath) != 0 || nr_net_cached("/dcp-pack") != 0 }
  private let packLoad = NSLock()
  private let dcpPack = Locked<(current: Bool, blobs: SharedDCPBlobs?, cams: [String: [J]])>((false, nil, [:]))
  private(set) var log = Locked([String]()); private var steps = 0, busyMs = 0.0, luaOpen = false
  private(set) var pluginReady = false
  /// data: the app's own folder; nr_net_start has been called for it
  let budget: DeviceBudget
  init(data: String, cores: Int, budget: DeviceBudget = DeviceBudget(conservative: false), event: @escaping (Event) -> Void) { self.budget = budget; self.data = data; root = data + "/root"; self.event = event; nr_cores = Int32(cores); raw = Workers("raw", budget.decoders(cores: cores)); magick = Magick(min(max(cores, 3), 6), tmp: data + "/tmp") }
  func note(_ s: String) { log.use { $0.append(s); if $0.count > 400 { $0.removeFirst(100) } } }
  private func emit(_ e: Event) { DispatchQueue.main.async { self.event(e) } }
  private func on<T>(_ f: @escaping () throws -> T) async throws -> T { try await lua.run { defer { if self.luaOpen { self.lua.after(0, "step") { self.step() } } }; return try f() } }
  private func real(_ p: String) -> String? { var b = [CChar](repeating: 0, count: 2200); return nr_real(p, &b) != 0 ? String(cString: b) : nil }
  private func eval(_ s: String) throws -> String { let r = String(cString: nr_lua_eval(s)); if r.hasPrefix("-") { throw Fail(String(r.dropFirst())) }; return String(r.dropFirst()) }
  private func step() { let t = ms(), w = Double((try? eval("return tostring(LR.step())")) ?? "") ?? -1; steps += 1; busyMs += ms() - t; if w >= 0 { lua.after(w, "step") { self.step() } } }
  private func put(_ p: String, _ d: Data) throws { guard let f = real(p) else { throw Fail("bad path " + p) }; try FileManager.default.createDirectory(atPath: (f as NSString).deletingLastPathComponent, withIntermediateDirectories: true); try d.write(to: URL(fileURLWithPath: f)) }
  /// host and sdk: the two Lua files that stand in for Lightroom. Persists extracted plug-in by hash so normal boot is <50ms!
  func start(host: Data, sdk: Data) async throws { try await on { [self] in let F = FileManager.default; try F.createDirectory(atPath: root, withIntermediateDirectories: true); withUnsafeMutablePointer(to: &nr_root) { p in _ = p.withMemoryRebound(to: CChar.self, capacity: 1100) { strlcpy2($0, root, 1100) } }; running = self
      let st = Reply(nr_net_state()), s = try? J(parse: st.data); guard st.code == 200, let s else { throw Fail(nr_net_server().map { String(cString: $0) } == "" ? "address" : "The mini PC could not be reached.") }; machine = s["machine"].string ?? ""; prefs = s["prefs"].string ?? "{}"
      let b = Reply.get("/bundle"); guard b.code == 200, b.data.count > 4 else { throw Fail("The plug-in could not be fetched from the mini PC.") }
      let bHash = fnv64(b.data), stampPath = root + "/.bundle.hash", oldHash = try? String(contentsOfFile: stampPath, encoding: .utf8)
      if oldHash != bHash {
        try? F.removeItem(atPath: root + "/plugin"); try? F.removeItem(atPath: root + "/state")
        let n = b.data.u32(0); var o = 4 + n
        for x in try J(parse: b.data.subdata(in: 4..<o)).array ?? [] { let z = x[1].int ?? 0; try put(x[0].string ?? "", b.data.subdata(in: o..<(o + z))); o += z }
        try? bHash.write(toFile: stampPath, atomically: true, encoding: .utf8)
      }
      /* what the plug-in saved here since: newer than the mini PC's copy */ let own = data + "/own"; for f in tree(own) { let d = try Data(contentsOf: URL(fileURLWithPath: own + "/" + f)); if f.hasSuffix("#gone") { if let r = real("/state/" + f.dropLast(5)) { try? F.removeItem(atPath: r) } } else { try put("/state/" + f, d) } }
      try put("/host/host.lua", host); try put("/host/lrsdk.lua", sdk); for d in ["/state/user/files/temp", "/state/home"] { try F.createDirectory(atPath: real(d)!, withIntermediateDirectories: true) }; presets = (try? J(parse: Reply.get("/presets").data).lua) ?? "{}"; icc = (try? Data(contentsOf: URL(fileURLWithPath: real("/plugin/profiles/ProPhoto.icc")!))) ?? Data()
      if !luaOpen { nr_lua_open(hostCall); luaOpen = true; _ = try eval("return assert(loadfile('/host/host.lua'))()") }
      else { _ = try eval("LR.cfg.machine=\(J.luaString(machine)); local r=getmetatable(LR.prefs).__raw; for k,v in pairs(assert(loadstring('return '..'\(prefs.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'").replacingOccurrences(of: "\n", with: "\\n"))'))()) do r[k]=v end; LR.prefsdirty=false") }
      seen = scan(); _ = try eval("LR.init()"); pluginReady = true
      // Quietly load universal /dcp-pack if already cached locally (0ms network)
      if Engine.hasPack { net.add { _ = self.loadDCPPack(cachedOnly: true) } } } }
  /// Standalone boot for Built-in Film Lab: no Mini PC, network, or commercial plug-in needed.
  func startStandalone(host: Data, sdk: Data) async throws { try await on { [self] in
      let F = FileManager.default
      try F.createDirectory(atPath: root, withIntermediateDirectories: true)
      withUnsafeMutablePointer(to: &nr_root) { p in _ = p.withMemoryRebound(to: CChar.self, capacity: 1100) { strlcpy2($0, root, 1100) } }
      running = self
      try put("/host/host.lua", host); try put("/host/lrsdk.lua", sdk)
      for d in ["/state/user/files/temp", "/state/home"] { try F.createDirectory(atPath: real(d)!, withIntermediateDirectories: true) }
      if !luaOpen { nr_lua_open(hostCall); luaOpen = true; _ = try eval("return assert(loadfile('/host/host.lua'))()") }
      if Engine.hasPack { net.add { _ = self.loadDCPPack(cachedOnly: true) } } } }
  /// Sensitometric negative density analysis for Built-in Film Lab.
  func analyzeNegative(_ id: Int, borderBuffer: Double) async throws -> FilmLab.Analysis {
    let m = try await small(id), (p, settings, _) = try await snapshot(id)
    return try await raw.run(urgent: true) {
      FilmLab.analyze(pic: m, profile: p.prof, neutral: p.neutral, settings: settings, borderBuffer: borderBuffer)
    }
  }
  /// where the picture is inside the film's edges, if that was measured. Reads a small file the first time
  func filmEdge(_ cache: String) -> [Double]? {
    var hit = filmScans.use { $0[cache + ".film"] }
    if hit == nil, let d = try? Data(contentsOf: URL(fileURLWithPath: cache + ".film2")), let s = NFScan(d) { hit = s; filmScans.use { if $0.count > 600 { $0.removeAll() }; $0[cache + ".film"] = s } }
    return hit.map { let r = $0.edge.rect; return [Double(r.0), Double(r.1), Double(r.2), Double(r.3)] } }
  /// Film Lab 2: measure one scan (film edge and densities). Kept in memory and next to the photo's other small files
  func scanFilm(_ id: Int) async throws -> (NFScan, Int32) {
    let (p, settings, _) = try await snapshot(id), b = box(settings), cropped = b != [0, 0, 1, 1]
    let key = p.src.cache + ".film" + (cropped ? String(format: "-%.3f-%.3f-%.3f-%.3f", b[0], b[1], b[2], b[3]) : "")
    if let hit = filmScans.use({ $0[key] }) { return (hit, p.info.filmCamera) }
    let file = URL(fileURLWithPath: p.src.cache + ".film2")
    if !cropped, let d = try? Data(contentsOf: file), let s = NFScan(d) { filmScans.use { $0[key] = s }; return (s, p.info.filmCamera) }
    let m = try await small(id)
    let s: NFScan = try await raw.run(urgent: true) { var s = NFScan(); if cropped { _ = nf_scan(m.p, Int32(m.w), Int32(m.h), b.map(Float.init), &s) } else { _ = nf_scan(m.p, Int32(m.w), Int32(m.h), nil, &s) }; return s }
    filmScans.use { if $0.count > 600 { $0.removeAll() }; $0[key] = s }
    if !cropped { try? s.data.write(to: file); try? FileManager.default.removeItem(atPath: p.src.cache + ".film1") } // .film1: measured by the first version, which took dark sides of a picture for film edge
    return (s, p.info.filmCamera) }
  /// when the photo was scanned, in seconds by the camera's clock; 0 when the file does not say
  func scanTime(_ id: Int) async -> Double { max(0, (try? await snapshot(id).0.info.time).map(Double.init) ?? 0) }
  /// what the average colour is at a tapped spot (0..1 of the uncropped picture)
  func filmColour(_ id: Int, _ x: Double, _ y: Double) async throws -> [Double] {
    let m = try await small(id); var c = [0.0, 0, 0], n = 0.0, f = [Float](repeating: 0, count: 4)
    for j in -4...4 { for k in -4...4 { let X = Int((x * Double(m.w - 1)).rounded()) + k, Y = Int((y * Double(m.h - 1)).rounded()) + j; if X < 0 || Y < 0 || X >= m.w || Y >= m.h { continue }; n += 1; nr_half(m.p + 4 * (Y * m.w + X), &f, 4); for q in 0..<3 { c[q] += Double(f[q]) } } }
    guard n > 0 else { throw Fail("Tap inside the photo") }; return c.map { $0 / n } }
  func loadDCPPack(cachedOnly: Bool = false) -> Int {
    packLoad.lock(); defer { packLoad.unlock() }
    let existing = dcpPack.use { ($0.current, $0.cams.count) }
    if existing.0 { return existing.1 }
    if !cachedOnly || nr_net_cached(Engine.packPath) != 0 {
      let n = installPack(Reply.get(Engine.packPath), current: true)
      if n > 0 { return n }
    }
    if existing.1 > 0 || nr_net_cached("/dcp-pack") == 0 { return existing.1 }
    return installPack(Reply.get("/dcp-pack"), current: false)
  }
  private func installPack(_ r: Reply, current: Bool) -> Int {
    guard r.code == 200, !r.data.isEmpty else { return 0 }
    var outLen = 0
    guard let rawPtr = r.data.withUnsafeBytes({ nr_inflate($0.bindMemory(to: UInt8.self).baseAddress!, r.data.count, &outLen) }) else { return 0 }
    let inflated = Data(bytesNoCopy: rawPtr, count: outLen, deallocator: .free)
    guard inflated.count > 4 else { return 0 }
    let hdrLen = inflated.u32(0); guard 4 + hdrLen <= inflated.count, let meta = try? J(parse: inflated.subdata(in: 4..<(4 + hdrLen))) else { return 0 }
    var blobs: [Data] = []; var at = 4 + hdrLen
    guard let lengths = meta["blobs"].array else { return 0 }
    for length in lengths {
      guard let blen = length.int, blen >= 0, blen <= inflated.count - at else { return 0 }
      blobs.append(inflated.subdata(in: at..<(at + blen)))
      at += blen
    }
    var cams: [String: [J]] = [:]
    if let obj = meta["cams"].object { for k in obj.keys { if let arr = obj[k]?.array { cams[k] = arr } } }
    guard at == inflated.count, !cams.isEmpty else { return 0 }
    let shared = SharedDCPBlobs(blobs)
    dcpPack.use { $0 = (current, shared, cams) }
    dcps.use { $0.removeAll() }
    note("dcp-pack ready: \(cams.count) cameras, \(blobs.count) shared blobs")
    return cams.count }
  var dcpPackCount: Int { dcpPack.use { $0.cams.count } }
  func evictRawCache() { rawLRU.use { $0.ready.removeAll(); $0.pending.removeAll() } }
  func relieveMemoryPressure() {
    evictRawCache()
    lua.add { [self] in
      // Leave the most recent pair for the active picture and its comparison.
      while used.count > 2 { photos[used.removeFirst() - 1].small = nil }
    }
  }
  private func tree(_ d: String) -> [String] { (FileManager.default.enumerator(atPath: d)?.allObjects as? [String] ?? []).filter { var x: ObjCBool = false; return FileManager.default.fileExists(atPath: d + "/" + $0, isDirectory: &x) && !x.boolValue }.sorted() }
  private func info(_ f: String) -> stat? { var s = stat(); return stat(f, &s) == 0 ? s : nil }
  // MARK: what the plug-in asks for
  fileprivate func host(_ op: String, _ a: String, _ b: String) -> String? { let F = FileManager.default
    switch op { case "presets": return presets; case "config": return J.obj(["home": "/state", "plugin": "/plugin", "win": false, "machine": .str(machine), "prefs": .str(prefs)]).lua
    case "mkdir": if let r = real(a) { try? F.createDirectory(atPath: r, withIntermediateDirectories: true) }; return "1"
    case "exists": return real(a).flatMap(info).map { $0.st_mode & S_IFMT == S_IFDIR ? "directory" : "file" }
    case "stat": return real(a).flatMap(info).map { s in
#if canImport(Darwin)
      "\(s.st_size) \(s.st_mtimespec.tv_sec)"
#else
      "\(s.st_size) \(s.st_mtim.tv_sec)"
#endif
      }
    case "copy": guard let x = real(a), let y = real(b), let d = try? Data(contentsOf: URL(fileURLWithPath: x)), (try? d.write(to: URL(fileURLWithPath: y))) != nil else { return nil }; return "1"
    case "list": var o: [String] = []; func walk(_ p: String) { let q = p.hasSuffix("/") ? String(p.dropLast()) : p; for n in ((try? F.contentsOfDirectory(atPath: real(q) ?? "")) ?? []).sorted() { let f = q + "/" + n, d = real(f).flatMap(info).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false; if b == "tree" { if d { walk(f) } else { o.append(f) } } else if b == "all" || !d { o.append(f) } } }; walk(a); return o.joined(separator: "\n")
    case "uuid": return UUID().uuidString; case "time": return "\(Date().timeIntervalSince1970)"; case "base64": return Data(a.utf8).base64EncodedString()
    case "prefs": let d = Array(a.utf8CString); if nr_net_later("/state", "/state", d, d.count - 1) == 0 { emit(.error("The plug-in settings could not be saved. Is the iPhone out of storage?")) }; return nil
    case "progress": emit(.progress(a)); return nil; case "toast": emit(.toast(a)); return nil; case "error": note(a); emit(.error(a)); return nil; case "open": emit(.open(a)); return nil
    case "busy": if a != "1" { keep() }; emit(.busy(a == "1")); return nil; case "select": emit(.select(Int(a) ?? 0)); return nil
    case "ask": if let j = try? J(parse: a) { emit(.ask(j)) }; return nil; case "window": if let j = try? J(parse: a) { emit(.window(j)) }; return nil; case "update": if let j = try? J(parse: a) { emit(.update(j.array ?? [])) }; return nil
    case "closewindow": keep(); emit(.closeWindow); return nil; case "reopen": return nil
    case "settings": guard let q = try? J(parse: a), let i = q["id"].int, i > 0, i <= photos.count else { return nil }; let s = tidy(q["settings"].object ?? Obj()); photos[i - 1].settings = s; emit(.settings(i, s)); return nil
    case "http": hid += 1; let id = String(hid); relay(a) { r in self.lua.add { self.http[id] = r.lua; self.step() } }; return id
    case "httpResult": return http.removeValue(forKey: a)
    case "render": return renderOp(a); case "exec": return exec(a); default: note("unknown op " + op); return nil } }
  /// Lua has one empty table for both [] and {}. An empty setting means "not set".
  private func tidy(_ s: Obj) -> Obj { var r = s; for k in s.keys { switch s[k]! { case .arr(let a) where a.isEmpty: r[k] = nil; case .obj(let o) where o.isEmpty: r[k] = nil; default: break } }; return r }
  private func renderOp(_ a: String) -> String? { guard let q = try? J(parse: a), let i = q["id"].int, i > 0, i <= photos.count, let out = q["out"].string.flatMap(real) else { return "bad request" }; let s = tidy(q["settings"].object ?? Obj()); guard case let l = look(s), l.ready else { return "wait" }; if let f = fails.removeValue(forKey: i) { return f }; guard let m = small(i) else { return "wait" }
    let t = ms(), p = photos[i - 1], sp = Space(rawValue: q["space"].string ?? "") ?? .sRGB, z = q["size"].array.map { ($0[0].int ?? 1024, $0[1].int ?? 1024) }, im = render(m, Plan(p.prof, p.neutral, s, l.look), box(s), size: z, space: sp); do { try tiff(im, sp == .proPhoto ? icc : nil).write(to: URL(fileURLWithPath: out)) } catch { return "\(error)" }; note("render \(im.w)x\(im.h) \(Int(ms() - t)) ms"); return nil }
  /// helper programs run on other cores; the plug-in's task sleeps until the answer is there
  private func exec(_ c: String) -> String? { if let r = runs[c] { if let r { runs[c] = nil; return r }; return "wait" }; let p = parseCommand(c), name = (p.args.first ?? "").split(separator: "/").last.map(String.init) ?? ""; guard name.hasPrefix("magick") || name.hasPrefix("convert") else { note("no helper " + c.prefix(300)); return "127" }
    runs.updateValue(nil, forKey: c); let t = ms(), out = p.out.flatMap(real), err = p.err.flatMap(real); magick.run(Array(p.args.dropFirst())) { code, o, e in self.lua.add { if let f = out { try? Data(o.utf8).write(to: URL(fileURLWithPath: f)) }; if let f = err { try? Data(e.utf8).write(to: URL(fileURLWithPath: f)) }; if code != 0 || !e.isEmpty { self.note("magick \(code) " + e.prefix(800)) }; self.note("magick \(Int(ms() - t)) ms"); self.runs.updateValue(String(code), forKey: c); self.step() } }; return "wait" }
  // MARK: film looks, small pictures
  private func look(_ s: Obj) -> (ready: Bool, look: Look?) { let u = lookId(s); if u.isEmpty { return (true, nil) }; switch looks[u] { case .some(.loading): return (false, nil); case .some(.none): return (true, nil); case .some(.some(let l)): return (true, l)
    case nil: looks[u] = .loading; net.add { let r = Reply.get("/look?id=" + enc(u)), l = r.code == 200 ? try? Look(r.data) : nil; self.lua.add { self.looks[u] = l.map { .some($0) } ?? LookState.none; if l == nil { self.emit(.error("The film look \(s["Look"]?["Name"].string ?? "") could not be loaded" + (r.code == 0 ? ": the mini PC is not reachable." : "."))) }; self.lookWaiters.removeValue(forKey: u)?.forEach { $0() }; self.step() } }; return (false, nil) } }
  func look(for s: Obj) async -> Look? { await withCheckedContinuation { k in lua.add { let l = self.look(s); if l.ready { k.resume(returning: l.look) } else { self.lookWaiters[lookId(s), default: []].append { k.resume(returning: self.look(s).look) } } } } }
  /// The working picture (6 MB each) is kept for the photos used last and read again when needed
  private func small(_ i: Int) -> Pic? { used.removeAll { $0 == i }; used.append(i); while used.count > budget.workingPhotos { photos[used.removeFirst() - 1].small = nil }; let p = photos[i - 1]; if let m = p.small { return m }
    if !loading.contains(i) { loading.insert(i); raw.add(urgent: true) { let r = Result { try self.smallOf(p.src) }; self.lua.add { self.loading.remove(i); switch r { case .success(let m): p.small = m; case .failure(let x): self.fails[i] = x.localizedDescription }; self.waiters.removeValue(forKey: i)?.forEach { $0() }; self.step() } } }; return nil }
  func small(_ i: Int) async throws -> Pic { try await withCheckedThrowingContinuation { k in lua.add { let give = { if let m = self.small(i) { k.resume(returning: m) } else { k.resume(throwing: Fail(self.fails.removeValue(forKey: i) ?? "The photo could not be read")) } }; if self.photos[i - 1].small != nil { give() } else { _ = self.small(i); self.waiters[i, default: []].append(give) } } } }
  private func readPic(_ f: String, _ m: J) -> Pic? { (try? Data(contentsOf: URL(fileURLWithPath: f), options: .alwaysMapped)).flatMap { Pic($0, m[0].int ?? 0, m[1].int ?? 0) } }
  private func smallOf(_ s: Source) throws -> Pic { if let m = try? J(parse: Data(contentsOf: URL(fileURLWithPath: s.cache + ".json"))), let p = readPic(s.cache + ".s", m["small"]) { return p }; return try withRaw(s.file) { r, _ in try shrink(r.h, r.info, Engine.SMALL) } }
  // MARK: raw files. Share one unpack per path while keeping different cameras parallel.
  private func openRaw(_ f: String) throws -> CachedRaw {
    var b = [CChar](repeating: 0, count: 16384)
    let h = nr_raw_open(f, &b, 16384)
    let j: J
    do { j = try J(parse: String(cString: b)) }
    catch { if let h { nr_raw_close(h) }; throw error }
    guard let h else { let e = j["error"].string ?? ""; throw Fail(e.range(of: "nsupported|not RAW", options: .regularExpression) != nil ? "not a camera raw file" : e) }
    return CachedRaw(f, h, Info(j), j)
  }
  private func cachedRaw(_ f: String) throws -> CachedRaw {
    enum Request { case hit(CachedRaw), wait(RawLoad), open(RawLoad) }
    let request = rawLRU.use { cache -> Request in
      if let i = cache.ready.firstIndex(where: { $0.path == f }) {
        let hit = cache.ready.remove(at: i)
        cache.ready.append(hit)
        return .hit(hit)
      }
      if let load = cache.pending[f] { return .wait(load) }
      let load = RawLoad()
      cache.pending[f] = load
      return .open(load)
    }
    switch request {
    case .hit(let entry): return entry
    case .wait(let load):
      load.ready.wait()
      return try load.result.get()
    case .open(let load):
      load.result = Result { try openRaw(f) }
      rawLRU.use { cache in
        guard cache.pending[f] === load else { return } // evicted during unpack
        cache.pending[f] = nil
        if case .success(let entry) = load.result! {
          cache.ready.append(entry)
          if cache.ready.count > budget.decodedRaws { cache.ready.removeFirst() }
        }
      }
      load.ready.leave()
      return try load.result.get()
    }
  }
  /// marks: the dust and hairs to leave out (DustMarks.text). Every caller says it, as the open file is shared
  func withRaw<T>(_ f: String, marks: String = "", _ use: ((h: OpaquePointer, info: Info), J) throws -> T) throws -> T {
    let entry = try cachedRaw(f); entry.lock.lock(); defer { entry.lock.unlock() }
    _ = nr_raw_marks(entry.h, marks)
    return try use((entry.h, entry.info), entry.j) }
  func withRawSensor<T>(_ f: String, marks: String = "", _ use: (NRSensor, Info) throws -> T) throws -> T {
    try withRaw(f, marks: marks) { r, _ in var s = NRSensor(); guard nr_raw_sensor(r.h, &s) != 0 else { throw Fail("Sensor data unavailable") }; return try use(s, r.info) } }
  private func shrink(_ h: OpaquePointer, _ i: Info, _ max: Int32) throws -> Pic { var w: Int32 = 0, k: Int32 = 0; let c = i.crop.map(Int32.init); guard let p = nr_raw_shrink(h, c, max, &w, &k) else { throw Fail("Not enough memory for this photo") }; return Pic(take: p, Int(w), Int(k)) }
  private func picShrink(_ m: Pic, _ max: Int32) throws -> Pic { var w: Int32 = 0, k: Int32 = 0; guard let p = nr_pic_shrink(m.p, Int32(m.w), Int32(m.h), max, &w, &k) else { throw Fail("Not enough memory for this photo") }; return Pic(take: p, Int(w), Int(k)) }
  private func profile(_ cam: String, camXYZ: [Double] = []) throws -> Profile {
    if dcpPackCount == 0 && Engine.hasPack { _ = loadDCPPack(cachedOnly: true) }
    if let p = dcps.use({ $0[cam] }) { return p }
    // 1. Try the local pack.
    let nk = normCam(cam)
    func decoded(_ read: () throws -> Profile) throws -> Profile? {
      do { return try read() }
      catch let error as Profile.FourChannel { throw error }
      catch { return nil }
    }
    if let (blobs, tags) = dcpPack.use({ pack -> (SharedDCPBlobs, [J])? in
      guard let blobs = pack.blobs, let tags = pack.cams[nk] else { return nil }
      return (blobs, tags)
    }), let p = try decoded({ try Profile(packTags: tags, shared: blobs) }) {
      dcps.use { $0[cam] = p }; return p
    }
    // 2. Try single /dcp?name=... (cached or mini PC / stand-in test server)
    let r = Reply.get("/dcp?name=" + enc(cam))
    if r.code == 200, let p = try decoded({ try Profile(r.data) }) { dcps.use { $0[cam] = p }; return p }
    // 3. Pure-offline fallback: synthesize from LibRaw's embedded cam_xyz + shared NLP negative profile template!
    let tpl = dcps.use { $0.values.first }
    if let p = Profile(synthesized: cam, camXYZ: camXYZ, template: tpl) {
      note("offline synthesized profile for " + cam); dcps.use { $0[cam] = p }; return p
    }
    if r.code == 404 { throw Fail("No Negative Lab profile for " + cam) }
    throw Fail("The camera profile is on the mini PC, which cannot be reached now") }
  private struct Read { let info: Info, ex: J, prof: Profile, small: Pic?, thumb: Pic }
  private func read(_ s: Source) throws -> Read { let size = ((try? FileManager.default.attributesOfItem(atPath: s.file))?[.size] as? NSNumber)?.intValue ?? 0
    func camera(_ ex: J, _ i: Info) -> String { ex["unique"].string ?? i.make + " " + i.model }
    func camXYZ(_ j: J) -> [Double] { (j["cam_xyz"].array ?? []).compactMap(\.number) }
    if let m = try? J(parse: Data(contentsOf: URL(fileURLWithPath: s.cache + ".json"))), m["v"].int == Engine.CV, m["size"].int == size, var t = readPic(s.cache + ".t", m["thumb"]) {
      // a smaller one from an earlier version: made again from the cached preview, without reading the raw file
      if max(t.w, t.h) < Int(Engine.THUMB), let a = readPic(s.cache + ".s", m["small"]), max(a.w, a.h) > Int(Engine.THUMB), let b = try? picShrink(a, Engine.THUMB), var o = m.object, (try? b.writeCache(to: URL(fileURLWithPath: s.cache + ".t"))) != nil { o["thumb"] = .arr([J(b.w), J(b.h)]); try? Data(J.obj(o).text.utf8).write(to: URL(fileURLWithPath: s.cache + ".json"), options: .atomic); t = b }
      let i = Info(m["i"]); return Read(info: i, ex: m["ex"], prof: try profile(camera(m["ex"], i), camXYZ: camXYZ(m["i"])), small: nil, thumb: t) }
    return try withRaw(s.file) { r, j in let ex = exifCamera(s.file), p = try profile(camera(ex, r.info), camXYZ: camXYZ(j)), a = try shrink(r.h, r.info, Engine.SMALL), t = try picShrink(a, Engine.THUMB); try? FileManager.default.createDirectory(atPath: (s.cache as NSString).deletingLastPathComponent, withIntermediateDirectories: true); let u = { (e: String) in URL(fileURLWithPath: s.cache + e) }; let meta = Data(J.obj(["v": J(Engine.CV), "size": J(size), "ex": ex, "i": j, "small": .arr([J(a.w), J(a.h)]), "thumb": .arr([J(t.w), J(t.h)])]).text.utf8); do { try t.writeCache(to: u(".t")); try meta.write(to: u(".json"), options: .atomic) } catch {}; self.io.add { if FileManager.default.fileExists(atPath: s.file) { try? a.writeCache(to: u(".s")) } }; return Read(info: r.info, ex: ex, prof: p, small: a, thumb: t) } }
  // MARK: photos
  func add(_ s: Source, rot: Int?, snap: String?) async throws -> Shot { let r = try await raw.run { try self.read(s) }; return try await on { [self] in let i = r.info, n = i.neutral, tt = xy2tt(r.prof.neutral2xy(n)), p = Photo(s, i, r.prof, n, rot ?? [3: 2, 5: 3, 6: 1][i.flip] ?? 0), f = { (v: Double) in J.num((v + 0.5).rounded(.down)) }; p.small = r.small; photos.append(p)
      let id = Int(try eval("return tostring(LR.add(" + J.obj(["name": .str(p.name), "width": J(i.crop[2]), "height": J(i.crop[3]), "make": .str(r.ex["make"].string ?? i.make), "model": .str(r.ex["model"].string ?? i.model), "iso": .num(i.iso), "aperture": .num(i.aperture), "shutter": .num(i.shutter), "focal": .num(i.focal), "lens": .str(i.lens), "temperature": f(tt[0]), "tint": f(tt[1])]).lua + "))")) ?? photos.count
      if r.small != nil { _ = small(id) }; if let t = snap { _ = try eval("LR.unsnap(\(id)," + J.luaString(t) + ")") }; return Shot(id: id, info: i, profile: r.prof, neutral: n, rot: p.rot, w: i.crop[2], h: i.crop[3], thumb: r.thumb, wb: tt.map { ($0 + 0.5).rounded(.down) }) } }
  func pixels(_ s: Source, marks: String = "") async throws -> Pic { try await raw.run(urgent: true) { try self.withRaw(s.file, marks: marks) { r, _ in try self.shrink(r.h, r.info, Engine.BIG) } } }
  func select(_ ids: [Int], active: Int) async { _ = try? await on { _ = try self.eval("LR.select{\(ids.map(String.init).joined(separator: ","))} LR.catalog.active=LR.catalog.photos[\(active)]") } }
  func snap(_ ids: [Int]) async -> [Int: String] { (try? await on { try Dictionary(uniqueKeysWithValues: ids.map { ($0, try self.eval("return LR.snap(\($0))")) }) }) ?? [:] }
  func restoreEdit(_ id: Int, _ snap: String, rotation: Int) async throws {
    try await lua.run {
      guard id > 0, id <= self.photos.count, !self.photos[id - 1].gone else { throw Fail("Photo was removed") }
      _ = try self.eval("LR.unsnap(\(id),\(J.luaString(snap)))")
      self.photos[id - 1].rot = rotation & 3
      self.step()
    }
  }
  func remove(_ id: Int) { lua.add { _ = try? self.eval("LR.remove(\(id))"); let f = self.photos[id - 1].src.file; self.photos[id - 1].small = nil; self.photos[id - 1].gone = true; self.rawLRU.use { $0.ready.removeAll { $0.path == f }; $0.pending[f] = nil } } }
  func rotate(_ id: Int, _ r: Int) { lua.add { self.photos[id - 1].rot = r & 3 } }
  func prepare(_ ids: [Int], _ s: Obj) {
    lua.add {
      let payload = J.obj(s).lua
      for i in ids { _ = try? self.eval("LR.prepare(\(i),\(payload))") }
      self.step()
    }
  }
  func call(_ s: String) { Task { do { _ = try await on { try self.eval(s) } } catch { emit(.error(error.localizedDescription)) } } }
  func menu(_ f: String) { call("LR.menu(\(J.luaString(f)))") }
  func tap(_ id: Int) { call("LR.event(\(id),'tap')") }
  func set(_ id: Int, _ v: J) { call("LR.event(\(id),'value',\(v.lua))") }
  /// for sliders: executes event + step synchronously in one Lua turn for minimal slider-to-photon latency
  func setNow(_ id: Int, _ v: J) async { _ = try? await lua.run(urgent: true) { _ = try self.eval("LR.event(\(id),'value',\(v.lua))"); self.step() } }
  func close(_ r: String) { call("LR.close(\(J.luaString(r)))") }
  func answer(_ id: String, _ v: J) { call("LR.answer(\(J.luaString(id)),\(v.lua))") }
  func image(_ p: String) -> Data? { real(p).flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) } }
  func report() async -> String { let l = log.use { $0.suffix(80).joined(separator: "\n") }; return l + "\nsteps \(steps) busy \(Int(busyMs)) ms\n" + ((try? await on { try self.eval("return LR.report()") }) ?? "") }
  func photoState(_ id: Int) async throws -> (src: Source, info: Info, prof: Profile, neutral: [Double], settings: Obj, look: Look?, rot: Int) {
    let (p, s, rot) = try await snapshot(id)
    return (p.src, p.info, p.prof, p.neutral, s, await look(for: s), rot) }
  private func snapshot(_ id: Int) async throws -> (Photo, Obj, Int) {
    try await on {
      guard id > 0, id <= self.photos.count, !self.photos[id - 1].gone else { throw Fail("Photo was removed") }
      let p = self.photos[id - 1]
      return (p, p.settings, p.rot)
    } }
  func preview(_ id: Int, _ extra: Obj = Obj(), full: Bool = false, size: Int? = 900) async throws -> Pixels { let m = try await small(id), (p, settings, _) = try await snapshot(id); var s = settings; s.merge(extra); if full { s.merge(FULL) }; let l = await look(for: s), q = s; return try await raw.run(urgent: true) { render(m, Plan(p.prof, p.neutral, q, l), box(q), size: size.map { ($0, $0) }, space: .sRGB) } }
  func previewRGBA(_ id: Int, _ extra: Obj = Obj(), full: Bool = false, size: Int? = 1100) async throws -> Pixels { let m = try await small(id), (p, settings, _) = try await snapshot(id); var s = settings; s.merge(extra); if full { s.merge(FULL) }; let l = await look(for: s), q = s; return try await raw.run(urgent: true) { render(m, Plan(p.prof, p.neutral, q, l), box(q), size: size.map { ($0, $0) }, space: .sRGB, stride: 4) } }
  /// white balance from a tapped spot (0..1 of the uncropped picture), like Lightroom's dropper
  func pickWhite(_ id: Int, _ x: Double, _ y: Double) async throws -> Obj { let m = try await small(id), p = try await on { self.photos[id - 1] }; var c = [0.0, 0, 0], n = 0.0, f = [Float](repeating: 0, count: 4); for j in -3...3 { for k in -3...3 { let X = Int((x * Double(m.w - 1)).rounded()) + k, Y = Int((y * Double(m.h - 1)).rounded()) + j; if X < 0 || Y < 0 || X >= m.w || Y >= m.h { continue }; n += 1; nr_half(m.p + 4 * (Y * m.w + X), &f, 4); for q in 0..<3 { c[q] += Double(f[q]) } } }
    let mx = c.max()!; if n == 0 || mx / n > 0.995 { throw Fail("That spot is overexposed. Tap the film border, not bare light.") }; let t = xy2tt(p.prof.neutral2xy(c.map { max($0 / mx, 1e-4) })); return ["WhiteBalance": "Custom", "Temperature": .num(min(50000, max(2000, t[0])).rounded()), "Tint": .num(min(150, max(-150, t[1])).rounded())] }
  // MARK: finished files
  /// a DNG for Lightroom. merged: fold the plug-in's mask into the main curves, so every version shows it. jpeg: packs the small picture inside
  func dng(_ id: Int, merged: Bool, jpeg: @escaping (Pixels) -> Data?) async throws -> Data { let (p, settings, r) = try await snapshot(id)
    let s = merged ? mergeCurves(settings) : settings, l = await look(for: s), m = try await small(id)
    let v = try await raw.run { render(m, Plan(p.prof, p.neutral, s, l), [0, 0, 1, 1], size: (1100, 1100), space: .sRGB, stride: 4) }
    return try await raw.run { try self.withRaw(p.src.file) { h, _ in var t: UnsafeMutablePointer<UInt32>?, n: Int32 = 0, z = 0; guard let b = nr_raw_pack(h.h, 512, 512, &t, &n, &z), let t else { throw Fail("Not enough memory for this photo") }; defer { free(b); free(t) }; var d = makeDNG(p.info, rot: r, p.prof, p.neutral, s, preview: v, jpeg: jpeg(v), look: l, tiles: Array(UnsafeBufferPointer(start: t, count: Int(n))), tile: 512, size: z); d.append(b, count: z); return d } } }
  struct Bitmap { let w: Int, h: Int, bits: Int, channels: Int, data: Data }
  /// every pixel, developed on CPU (used on Linux and as accuracy reference / fallback on iOS)
  func develop(_ id: Int, long: Int?, space: Space, bits: Int, channels: Int, sharpen: Double, best: Bool = true, clean: Bool = false) async throws -> (Bitmap, Info) { let (p, s, rot) = try await snapshot(id), l = await look(for: s)
    return try await raw.run { try self.withRaw(p.src.file, marks: DustMarks.text(s)) { h, _ in var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]; let t = ms(); guard let px = nr_raw_full(h.h, fileQuality(s, best: best, clean: clean, period: p.info.period), &w, &k, &sc) else { throw Fail("Not enough memory for this photo") }; let b = box(s), c = p.info.crop.map(Double.init), x0 = Int(c[0] + b[0] * c[2]), y0 = Int(c[1] + b[1] * c[3]), cw = max(1, min(Int(w) - x0, Int((b[2] - b[0]) * c[2]))), ch = max(1, min(Int(k) - y0, Int((b[3] - b[1]) * c[3]))), f = long.map { min(1, Double($0) / Double(max(cw, ch))) } ?? 1
        var W = max(1, Int((Double(cw) * f).rounded())), H = max(1, Int((Double(ch) * f).rounded())); if rot & 1 == 1 { swap(&W, &H) }; var o = Data(count: W * H * channels * bits / 8); let m = space == .proPhoto ? [1, 0, 0, 0, 1, 0, 0, 0, 1] : space.matrix.map(Float.init), t2 = ms(); var d = NRDevelop(); d.px = px; d.w = w; d.h = k; d.scale = (sc[0], sc[1], sc[2]); d.crop = (Int32(x0), Int32(y0), Int32(cw), Int32(ch)); d.rot = Int32(rot); d.W = Int32(W); d.H = Int32(H); d.sharpen = Float(sharpen); d.M = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]); d.curve = space.curve; d.bits = Int32(bits); d.stride = Int32(channels)
        let plan = Plan(p.prof, p.neutral, s, l, fine: true); if plan.photo != nil { var sw: Int32 = 0, sh: Int32 = 0; let c = p.info.crop.map(Int32.init); guard let m = nr_raw_shrink(h.h, c, 1100, &sw, &sh) else { throw Fail("Not enough memory for this photo") }; plan.finish = plan.light(m, Int(sw), Int(sh), b); free(m); d.area = (c[0], c[1], c[2], c[3]) }
        let ok = plan.with { q in o.withUnsafeMutableBytes { nr_develop(&d, q, $0.baseAddress!, nil) } }; if ok == 0 { throw Fail("Not enough memory for this photo") }; self.note("develop \(W)x\(H): colour \(Int(t2 - t)), picture \(Int(ms() - t2)) ms"); return (Bitmap(w: W, h: H, bits: bits, channels: channels, data: o), p.info) } } }
  /// the uncropped picture at full size in camera colour, for looking closely
  func full(_ s: Source, quality: Int32 = 0, marks: String = "") async throws -> (Pic, Info) { try await raw.run(urgent: true) { try self.withRaw(s.file, marks: marks) { h, _ in var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]; guard let px = nr_raw_full(h.h, quality, &w, &k, &sc) else { throw Fail("Not enough memory for this photo") }; let c = h.info.crop.map(Int32.init); guard let o = nr_full_half(px, w, &sc, c) else { throw Fail("Not enough memory for this photo") }; return (Pic(take: o, Int(c[2]), Int(c[3])), h.info) } } }
  // MARK: internet and saving
  private func relay(_ q: String, _ done: @escaping (J) -> Void) { net.add { [self] in func go() -> J { let r = Reply.post("/relay", Data(q.utf8)); return (try? J(parse: r.data)) ?? .obj(["error": "The mini PC is not reachable"]) }; let r = go(); guard let h = r["ask"].string else { return done(r) }; let id = asks.use { a -> Int in let n = (a.keys.max() ?? 0) + 1; a[n] = { ok in self.net.add { if !ok { return done(.obj(["error": r["error"]])) }; _ = Reply.post("/allow?host=" + enc(h), Data()); done(go()) } }; return n }; emit(.allow(id, h)) } }
  func allowed(_ id: Int, _ ok: Bool) { asks.use { $0.removeValue(forKey: id) }?(ok) }
  private func scan() -> [String: String] { var o: [String: String] = [:]; for d in ["Library", "home"] { for f in tree(root + "/state/" + d) { let p = d + "/" + f; if let s = info(root + "/state/" + p) {
#if canImport(Darwin)
    o[p] = "\(s.st_size) \(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec)"
#else
    o[p] = "\(s.st_size) \(s.st_mtim.tv_sec).\(s.st_mtim.tv_nsec)"
#endif
  } } }; return o }
  /// keep the plug-in's own files (presets, roll list, licence backup): here, and on the mini PC
  private func keep() { lua.after(400, "keep") { [self] in guard let was = seen else { return }; let now = scan(); seen = now; for f in Set(now.keys).union(was.keys) where now[f] != was[f] { let b = now[f] == nil ? nil : try? Data(contentsOf: URL(fileURLWithPath: root + "/state/" + f)), path = "/own?path=" + enc(f), own = data + "/own/" + f, F = FileManager.default; try? F.createDirectory(atPath: (own as NSString).deletingLastPathComponent, withIntermediateDirectories: true); if b == nil { try? F.removeItem(atPath: own) } else { try? F.removeItem(atPath: own + "#gone") }; let d = b ?? Data(); try? d.write(to: URL(fileURLWithPath: b == nil ? own + "#gone" : own)); let ok = d.withUnsafeBytes { nr_net_later(path + (b == nil ? "&gone" : ""), path, $0.bindMemory(to: CChar.self).baseAddress ?? UnsafePointer(bitPattern: 1), d.count) }; if ok == 0 { emit(.error("Could not save " + (f as NSString).lastPathComponent)) } } } } }
private func strlcpy2(_ d: UnsafeMutablePointer<CChar>, _ s: String, _ n: Int) -> Int { let u = Array(s.utf8CString.prefix(n)); d.update(from: u, count: u.count); return u.count }
/// Camera make and model exactly as written in the file (Lightroom shows these; LibRaw tidies them).
func exifCamera(_ path: String) -> J { guard let f = FileHandle(forReadingAtPath: path) else { return .null }; defer { try? f.close() }; func at(_ o: Int, _ n: Int) -> [UInt8] { try? f.seek(toOffset: UInt64(o)); return [UInt8]((try? f.read(upToCount: n)) ?? Data()) }
  func find(_ b: [UInt8], _ s: String) -> Int? { let k = Array(s.utf8), n = b.count - k.count; if n < 0 { return nil }; for i in 0...n where b[i] == k[0] && b[i..<(i + k.count)].elementsEqual(k) { return i }; return nil }
  let h = at(0, 65536 + 16); guard h.count > 100 else { return .null }; var o = 0; if h.starts(with: Array("FUJIFILM".utf8)) { let j = h[84..<88].reduce(0) { $0 << 8 | Int($1) }; guard let k = find(at(j, 65542), "Exif\0\0") else { return .null }; o = j + k + 6 } else if Array(h[4..<8]) == Array("ftyp".utf8) { guard let k = find(h, "CMT1") else { return .null }; o = k + 4 }
  let t = at(o, 8); guard t.count == 8 else { return .null }; let le = t[0] == 73; func n(_ b: ArraySlice<UInt8>) -> Int { (le ? b.reversed() : Array(b)).reduce(0) { $0 << 8 | Int($1) } }; let d = o + n(t[4..<8]), c = at(d, 2 + 12 * 200); guard c.count > 14 else { return .null }; var r: [Int: String] = [:]; for i in 0..<min(200, n(c[0..<2])) { let e = 2 + 12 * i; guard e + 12 <= c.count else { break }; let tag = n(c[e..<(e + 2)]); if [271, 272, 50708].contains(tag) { let z = n(c[(e + 4)..<(e + 8)]); guard z < 4096 else { continue }; let v = z > 4 ? at(o + n(c[(e + 8)..<(e + 12)]), z) : Array(c[(e + 8)..<(e + 8 + z)]); r[tag] = String(decoding: v.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces) } }
  guard let a = r[271], let b = r[272] else { return .null }; var x: Obj = ["make": .str(a), "model": .str(b)]; if let u = r[50708] { x["unique"] = .str(u) }; return .obj(x) }
