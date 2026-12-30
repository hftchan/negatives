// The library of rolls and everything the screens show. All of it lives on the main thread; the heavy work is in the engine.
import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
@Observable final class Photo: Identifiable, Hashable { let id: String, src: Source, roll: Roll; var shot: Shot?; var s: Obj = FULL { didSet { version &+= 1 } }; var version = 0; var rot = 0; /* what you changed (no_touched) */ var touch: Int32 = 0; var snap: String?
  var framing = Framing()
  var versions: [EditVersion] = []
  var filmLab: FilmLab.Recipe?
  var reference = false
   var thumb: UIImage?; var done = false; var failed: String?; @ObservationIgnored var plan: (ver: Int, look: Look?, plan: Plan)?; @ObservationIgnored var dirty = false; @ObservationIgnored var thumbUploadedVersion = -1
  init(_ r: Roll, _ name: String) { roll = r; id = r.id + "/" + name; src = Source(file: Model.dir("d/raw/" + id), cache: Model.dir("d/c/" + id)) }
  var name: String { src.name }; var title: String { (name as NSString).deletingPathExtension }; var eid: Int? { shot?.id }
  static func == (a: Photo, b: Photo) -> Bool { a === b }; func hash(into h: inout Hasher) { h.combine(id) }
  var crop: CGRect { get { let b = box(s); return CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]) } }
  /// pixels of the finished picture, turned upright
  var pixels: (Int, Int) { guard let h = shot else { return (0, 0) }; let w = Int(crop.width * Double(h.w)), k = Int(crop.height * Double(h.h)); return rot & 1 == 1 ? (k, w) : (w, k) } }
@Observable final class Roll: Identifiable, Hashable { let id: String; var name: String; var photos: [Photo] = []; @ObservationIgnored var saved: [String: (rot: Int, snap: String?, framing: Framing, versions: [EditVersion], filmLab: FilmLab.Recipe?, updatedAt: Int64)] = [:]; @ObservationIgnored var gone = false; var coming = 0; var opened = false; var updatedAt: Int64 = 0
  /// what was found out without you, which photos you turned yourself, and the films in this roll (Smart.swift)
  @ObservationIgnored var seen: [String: Seen] = [:]
  var turned = Set<String>()
  var films: [FilmPart] = []
  var turns = 0
  /// the photos on this device by name
  var here: [String: Photo] = [:]
  @ObservationIgnored var filmNames: [String: String] = [:]
  @ObservationIgnored var filmNamesAt: Int64 = 0
  @ObservationIgnored var marks: [String: (at: Int64, mark: Mark)] = [:]
  @ObservationIgnored var studying = false
  @ObservationIgnored var studyAgain = false
  @ObservationIgnored var refresh: Task<Void, Never>?
  func take(_ l: [String: Model.Preview]) { for (n, p) in l { if let d = p.jpg { previews[n] = d }; previewTags[n] = p.tag; previewRot[n] = p.rot } }
  @ObservationIgnored var previewTags: [String: String] = [:]
  /// how a picture of your own edit was turned when it was drawn
  @ObservationIgnored var previewRot: [String: Int] = [:]
  /// every photo by name, in the order they were scanned
  var order: [String] { Set(photos.map(\.name)).union(ghosts).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
  /// photos without their original on this device; what the mini PC has; what is being fetched
  var ghosts: [String] = []
  var cloud = Set<String>()
  var previews: [String: Data] = [:]
  var waiting = Set<String>()
  var downloadBatchTotal = 0
  var downloadBatchDone = 0
  var fractions: [String: Double] = [:]
  var downloadProgress: Double { min(Double(max(1, downloadBatchTotal)), Double(downloadBatchDone) + fractions.values.reduce(0, +)) }
  var loadingPreviews = false
  var waitingWiFi = false
  var previewNotice = ""
  var heldDownloads: [String] = []
  @ObservationIgnored var retries = 0
  @ObservationIgnored var needsScan = false
  @ObservationIgnored var sizes: [String: Int64] = [:]
  @ObservationIgnored var removed: [String: Int64] = [:]
  @ObservationIgnored var queue: [String] = []
  @ObservationIgnored var download: Task<Bool, Never>?
  @ObservationIgnored var openNext: String?
  @ObservationIgnored var paused = false
  @ObservationIgnored var previewsTried = false
  @ObservationIgnored var upload: Task<Bool, Never>?
  @ObservationIgnored var uploadAgain = false
  var nameUpdatedAt: Int64 = 0
  init(_ id: String, _ name: String) { self.id = id; self.name = name }; static func == (a: Roll, b: Roll) -> Bool { a === b }; func hash(into h: inout Hasher) { h.combine(id) }
  var done: Int { photos.filter(\.done).count }; var totalCount: Int { photos.count + ghosts.count }; var date: Date? { Int(id.prefix(8), radix: 36).map { Date(timeIntervalSince1970: Double($0) / 1000) } } }
enum Route: Hashable { case roll(Roll), editor(Roll) }
final class FilmLabSession {
  let photos: [Photo]
  let backups: [String: (settings: Obj, recipe: FilmLab.Recipe?, done: Bool)]
  var usedDrafts = Set<String>()
  init(photos: [Photo]) {
    self.photos = photos
    var b: [String: (Obj, FilmLab.Recipe?, Bool)] = [:]
    for p in photos { b[p.id] = (p.s, p.filmLab, p.done) }
    self.backups = b
  }
}
@Observable final class Model { static let shared = Model(); enum Phase: Equatable { case starting, ready, address, failed(String) }
  var phase = Phase.starting; var rolls: [Roll] = []; var path: [Route] = []; var windows: [PlugWindow] = []; var filmLabSession: FilmLabSession? { didSet { greyPick = false; dustTool = nil; lightAt = nil; past = [:]; next = [:] } }; /* the next tap on the photo names something grey */ var greyPick = false; var toast: String?; var plugBusy = false; var progress = ""; var managing = false; var convertSet: [Photo] = []; var exporting: ExportJob?; var showSettings = false; var choosing: [Photo]?; var current: Photo? {
    didSet { if current == nil, oldValue != nil { GPU.shared?.trim() } }
  }; var online = false; var pluginReady = false
  var engineMode: ConversionEngine = {
    if Model.testing { return .plugin }
    if let raw = UserDefaults.standard.string(forKey: "conversionEngine"), let mode = ConversionEngine(rawValue: raw) { return mode }
    return .plugin
  }() { didSet { UserDefaults.standard.set(engineMode.rawValue, forKey: "conversionEngine") } }
  var editingFilm: Bool { !windows.isEmpty || filmLabSession != nil }
  var offlineMode = UserDefaults.standard.bool(forKey: "offlineMode") { didSet { UserDefaults.standard.set(offlineMode, forKey: "offlineMode"); nr_net_offline(offlineMode ? 1 : 0); if offlineMode { stopLiveSync() } else { nr_net_flush(); syncNow(); startLiveSync() } } }
  var dcpCount = 0; var looksTotal = 0; var looksCached = 0; var syncingOffline = false; var syncingRolls = false; var lastSync: Date?
  var downloadingRolls = Set<String>()
  var isBackground = false
  var fetchingAll = false
  var stopDownloads = false
  var downloadStatus = ""
  var syncIssue: String?
  @ObservationIgnored var serverFull = false // the mini PC refused a photo for lack of space
  /// why the mini PC cannot be reached; nil when it answered last time
  var lost: String?
  var liveSyncConnected = false
  var copiedFilmLook: FilmLab.Recipe?
  @ObservationIgnored var syncTesting = false
  @ObservationIgnored var liveSyncTask: Task<Void, Never>?
  @ObservationIgnored var midEditTask: Task<Void, Never>?
  /// rolls whose analysis was started here
  /// rolls deleted here that the mini PC may not know about yet
  @ObservationIgnored var deletedRolls = UserDefaults.standard.dictionary(forKey: "deletedRolls") as? [String: Int64] ?? [:] { didSet { UserDefaults.standard.set(deletedRolls, forKey: "deletedRolls") } }
  @ObservationIgnored private(set) var engine: Engine!; @ObservationIgnored private var byID: [Int: Photo] = [:]; @ObservationIgnored private var early: [Int: Obj] = [:]; @ObservationIgnored private var saving: [String: Task<Void, Never>] = [:]; @ObservationIgnored private var drawing = Workers("thumb", 2, .utility); @ObservationIgnored private var looksCache: [String: Look?] = [:]; @ObservationIgnored private var toastTask: Task<Void, Never>?; @ObservationIgnored private var starting = false
  static let data = NSHomeDirectory() + "/Library/Negatives"; static func dir(_ p: String) -> String { data + "/" + p }
  static let info = Bundle.main.infoDictionary ?? [:], testing = info["SelfTest"] as? Bool ?? false, version = info["CFBundleVersion"] as? String ?? "?"
  var server: String { String(cString: nr_net_server()) }; var window: PlugWindow? { windows.last }
  // MARK: starting
  func start() { guard !starting else { return }; starting = true; phase = .starting; SyncClient.installTransport(); nr_cal_dir(Model.dir("d/cal")); if engine == nil { try? FileManager.default.createDirectory(atPath: Model.data, withIntermediateDirectories: true); _ = nr_net_start(Model.data, Model.info["MiniPC"] as? String ?? "", Model.testing ? 1 : 0); if !Model.testing && offlineMode { nr_net_offline(1) }; if !Model.testing { try? FileManager.default.removeItem(atPath: Model.dir("d/out")) }; engine = Engine(data: Model.data, cores: ProcessInfo.processInfo.activeProcessorCount, budget: GPU.shared?.budget ?? DeviceBudget(conservative: true)) { [weak self] in self?.on($0) }; restore() }
    let t = ms(); Task { @MainActor in defer { starting = false }; let f = { try Data(contentsOf: Bundle.main.url(forResource: $0, withExtension: "lua")!) }
      let hasBundle = nr_net_cached("/bundle") != 0
      if server.isEmpty && !hasBundle {
        if !Model.testing && engineMode == .builtin {
          do { try await engine.startStandalone(host: f("host"), sdk: f("lrsdk")); pluginReady = engine.pluginReady; phase = .ready
            for case .roll(let r) in path { open(r) }; for r in rolls where r.photos.contains(where: { $0.thumb == nil }) { loadLocalPhotos(r) }
          } catch { phase = .failed(error.localizedDescription) }
        } else { phase = .address }
        return
      }
      do { try await engine.start(host: f("host"), sdk: f("lrsdk")); pluginReady = engine.pluginReady; phase = .ready; let up = Int(ms() - t); measure("started", ["ms": J(up), "rolls": J(rolls.count), "photos": J(rolls.reduce(0) { $0 + $1.photos.count }), "cores": J(ProcessInfo.processInfo.activeProcessorCount), "version": .str(Model.version), "ios": .str(UIDevice.current.systemVersion), "gpu": .str(GPU.shared?.dev.name ?? "none"), "offline": .bool(offlineMode)])
        for case .roll(let r) in path { open(r) }; if !Model.testing { for r in rolls where r.photos.contains(where: { $0.thumb == nil }) { loadLocalPhotos(r) }; stock(); syncNow(); startLiveSync(); resumePersistedDownloads() }
      } catch {
        if !Model.testing && engineMode == .builtin {
          do { try await engine.startStandalone(host: f("host"), sdk: f("lrsdk")); pluginReady = engine.pluginReady; phase = .ready
            for case .roll(let r) in path { open(r) }; for r in rolls where r.photos.contains(where: { $0.thumb == nil }) { loadLocalPhotos(r) }; syncNow(); startLiveSync(); resumePersistedDownloads()
            return
          } catch {}
        }
        phase = error.localizedDescription == "address" ? .address : .failed(error.localizedDescription)
      } } }
  func useBuiltInEngine() { engineMode = .builtin; if phase != .ready { start() } }
  func setServer(_ a: String) -> Bool { let ok = nr_net_set(a.trimmingCharacters(in: .whitespaces)) != 0; if ok { lost = nil; stopLiveSync(); if phase != .ready || !pluginReady { start() } else { syncNow(verbose: true); startLiveSync() } }; return ok }
  func measure(_ what: String, _ d: Obj) { if Model.testing || offlineMode { return }; let b = Data(("APP " + what + " " + J.obj(d).text).utf8); engine.net.add { let r = Reply.post("/log", b); DispatchQueue.main.async { self.online = r.code == 200 } } }
  /// Cache the camera pack and film looks for offline editing.
  func stock() {
    guard !syncingOffline else { return }
    syncingOffline = true
    engine.net.add { [self] in
      let dc = engine.loadDCPPack()
      let list = (try? J(parse: Reply.get("/looks").data))?.array ?? []
      let total = list.count
      var cached = 0
      for k in list {
        if let s = k.string {
          let r = Reply.get("/look?id=" + enc(s))
          if r.code == 200 { cached += 1 }
        }
      }
      DispatchQueue.main.async {
        self.dcpCount = dc
        self.looksTotal = total
        self.looksCached = cached
        self.syncingOffline = false
      }
    }
  }
  func refreshOfflineStatus() {
    dcpCount = engine?.dcpPackCount ?? 0
    if dcpCount == 0, Engine.hasPack {
      engine?.net.add { let n = self.engine.loadDCPPack(); DispatchQueue.main.async { self.dcpCount = n } }
    }
  }
  private func restore() { let F = FileManager.default; for f in ((try? F.contentsOfDirectory(atPath: Model.dir("d/s"))) ?? []).sorted() where f.hasSuffix(".json") { guard let j = try? J(parse: Data(contentsOf: URL(fileURLWithPath: Model.dir("d/s/" + f)))), let id = j["id"].string else { continue }; let r = Roll(id, j["name"].string ?? "Roll"); r.updatedAt = Int64(j["updatedAt"].number ?? 0); r.nameUpdatedAt = Int64(j["nameUpdatedAt"].number ?? 0); r.takeFilmNames(j); for (k, v) in (j["photos"].object.map { o in o.keys.map { ($0, o[$0]!) } } ?? []) { if let t = v["deletedAt"].number, t > 0 { r.removed[k] = Int64(t); continue }; let versions = v["versions"].string.flatMap { try? JSONDecoder().decode([EditVersion].self, from: Data($0.utf8)) } ?? []
      let fl = v["filmLab"].string.flatMap { try? JSONDecoder().decode(FilmLab.Recipe.self, from: Data($0.utf8)) }
      r.seen[k] = Seen(v); if v["turned"].bool ?? ((v["rot"].int ?? 0) != 0) { r.turned.insert(k) }
      r.saved[k] = (v["rot"].int ?? 0, v["snap"].string, Framing(angle: v["angle"].number ?? 0, stretch: v["stretch"].number ?? 0), versions, fl, Int64(v["updatedAt"].number ?? 0)) }; rolls.append(r); if !r.saved.isEmpty { loadPreviews(r) } }
    for id in ((try? F.contentsOfDirectory(atPath: Model.dir("d/raw"))) ?? []).sorted() where !rolls.contains(where: { $0.id == id }) && !id.hasPrefix(".") { rolls.append(Roll(id, nextName())) }
    for r in rolls { let d = Model.dir("d/raw/" + r.id); for f in (try? F.contentsOfDirectory(atPath: d)) ?? [] where f.hasPrefix(".") { try? F.removeItem(atPath: d + "/" + f) /* a download the last run did not finish */ }; scan(r) }; for r in rolls where r.photos.isEmpty && r.saved.isEmpty { delete(r) }; rolls.sort { max($0.updatedAt, 0) > max($1.updatedAt, 0) || ($0.updatedAt == $1.updatedAt && $0.id > $1.id) } }
  private func nextName() -> String { var n = 1; while rolls.contains(where: { $0.name == "Roll \(n)" }) { n += 1 }; return "Roll \(n)" }
  /// photos that are in storage but not in the roll yet
  @discardableResult func scan(_ r: Roll) -> [Photo] { let have = Set(r.photos.map(\.name)), new = ((try? FileManager.default.contentsOfDirectory(atPath: Model.dir("d/raw/" + r.id))) ?? []).filter { !$0.hasPrefix(".") && !have.contains($0) }.map { n -> Photo in let p = Photo(r, n); if let s = r.saved[n] { p.rot = s.rot; p.snap = s.snap; p.framing = s.framing; p.versions = s.versions; p.filmLab = s.filmLab }; p.thumb = UIImage(contentsOfFile: p.src.cache + ".jpg"); p.done = p.snap.map(Model.converted) ?? false; p.judge(); return p }; r.photos = (r.photos + new).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }; for p in new { if let t = r.removed.removeValue(forKey: p.name) { r.saved[p.name] = (0, nil, Framing(), [], nil, t + 1) /* imported again */; r.turned.remove(p.name) } }; tally(r); return new }
  /// a saved edit that has a converted curve: the red curve no longer starts at 0
  static func converted(_ snap: String) -> Bool { guard let a = snap.range(of: "ToneCurvePV2012Red\"]={") else { return false }; return converted(snap[a.upperBound...].prefix { $0 != "}" }.split(separator: ",").compactMap { Double($0.split(separator: "=").last ?? "") }) }
  static func converted(_ c: [Double]) -> Bool { c.count > 4 || (c.first ?? 0) > 0 }
  // MARK: photos into the engine
  func open(_ r: Roll) { guard phase == .ready else { return }; r.opened = true; fetchCalibration(r); if r.ghosts.contains(where: { r.previews[$0] == nil }) { refreshPreviews(r) }; loadLocalPhotos(r) }
  func loadLocalPhotos(_ r: Roll) { let l = r.photos.filter { $0.shot == nil && $0.failed == nil }; for p in l { p.failed = nil; load(p) } }
  @ObservationIgnored private var inFlight = Set<String>(); @ObservationIgnored private var batch = (n: 0, t: 0.0)
  private func load(_ p: Photo) { guard inFlight.insert(p.id).inserted else { return }; if batch.n == 0 { batch.t = ms() }; batch.n += 1; Keeper.shared.work("load", true); p.roll.coming += 1; let fresh = p.snap == nil, before = p.snap, turned = p.rot; Task { @MainActor in do { let s = try await engine.add(p.src, rot: fresh && p.roll.seen[p.name]?.look == nil ? nil : p.rot, snap: p.snap); if p.roll.gone || !p.roll.photos.contains(p) /* deleted while it was read */ { engine.remove(s.id) } else {
      // an edit from another device, or a turn, that came while the photo was still being read
      let newer = p.snap != before || (!fresh && p.rot != turned)
      p.shot = s; if !newer { p.rot = s.rot }; byID[s.id] = p; if let e = early.removeValue(forKey: s.id) { took(p, e) } else { redraw(p) }
      if newer, let snap = p.snap { try? await engine.restoreEdit(s.id, snap, rotation: p.rot); redraw(p); if current === p { NotificationCenter.default.post(name: .redraw, object: p) }; if changed.contains(p) { keep(p) } } else { await baseline(p, s.id, before) } } } catch { let t = error.localizedDescription; p.failed = t; say("\(p.name): \(t)"); if t.contains("not a camera"), !p.roll.cloud.contains(p.name) { remove(p) } }
      inFlight.remove(p.id); p.roll.coming -= 1; if inFlight.isEmpty { measure("loaded", ["photos": J(batch.n), "ms": J(Int(ms() - batch.t))]); batch = (0, 0); Keeper.shared.work("load", false) }; if p.roll.coming == 0 { upright(p.roll); study(p.roll) } } }
  /// How a photo looks before you touch it. It keeps its old time, so opening a roll never replaces an edit you made on another device.
  @MainActor private func baseline(_ p: Photo, _ id: Int, _ before: String?) async {
    let snap = await engine.snap([id])[id], r = p.roll
    guard !r.gone else { return }
    if let snap, p.snap == before {
      p.snap = snap
      r.saved[p.name] = (p.rot, snap, p.framing, p.versions, p.filmLab, max(1, r.saved[p.name]?.updatedAt ?? 1))
    }
    if snap == nil || (before == nil && p.snap == snap) { keep(p) }
  }
  func newRoll() -> Roll { let r = Roll(String(Int(Date().timeIntervalSince1970 * 1000), radix: 36) + String((0..<3).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! }), nextName()); r.updatedAt = Model.stamp; rolls.insert(r, at: 0); return r }
  /// files that are already in d/raw/<roll>
  func arrived(_ r: Roll, last: Bool) { guard !r.gone else { return }; scan(r); if r.photos.isEmpty && r.saved.isEmpty { if last { delete(r) } } else { writeLocalMetadata(r); open(r); if last { pushRollToServer(r) } } }
  private func took(_ p: Photo, _ s: Obj) { p.s = s; let done = Model.converted(flat(s["ToneCurvePV2012Red"] ?? .null))
    if p.done != done { p.done = done }
    redraw(p) }
  func photo(_ eid: Int) -> Photo? { byID[eid] }
  /// O(1) version-checked Plan lookup: zero JSON serialization on the 120 Hz draw path!
  func plan(_ p: Photo) -> Plan? {
    if !p.reference, let c = p.plan, c.ver == p.version { return c.plan }
    guard let h = p.shot else { return nil }; let u = lookId(p.s); if !u.isEmpty, looksCache[u] == nil { let s = p.s; looksCache[u] = .some(nil); Task { @MainActor in let l = await engine.look(for: s); looksCache[u] = .some(l); for q in byID.values where lookId(q.s) == u { q.plan = nil; q.version &+= 1; redraw(q) }; NotificationCenter.default.post(name: .redraw, object: nil) } }
    let l = looksCache[u] ?? nil, q = Plan(h.profile, h.neutral, p.s, l)
    if q.photo != nil, let pic = h.thumb { q.finish = q.light(pic.p, pic.w, pic.h, box(p.s)); q.finish?.across = Double(h.w) }
    p.plan = (p.version, l, q); return q }
  /// small pictures for the grids: debounced while live editing so CPU never fights 120 Hz Metal preview
  func redraw(_ p: Photo) { p.judge(); guard !isBackground, !p.dirty, p.shot?.thumb != nil else { return }; p.dirty = true; DispatchQueue.main.asyncAfter(deadline: .now() + (!editingFilm ? 0.02 : 0.35)) { [self] in p.dirty = false; guard !isBackground, let pic = p.shot?.thumb, let q = plan(p) else { return }; let b = box(p.s), rot = p.rot, framing = p.framing, live = editingFilm, file = p.src.cache + ".jpg", ver = p.version, own = p.own, print = p.roll.seen[p.name]?.print, h = p.shot!, eng: Engine = engine, cache = p.src.cache, shouldUpload = !live && own && canSync && syncable(p.roll.id) && p.thumbUploadedVersion != ver, rollId = p.roll.id, name = p.name; drawing.add { let im = UIImage(pixels: own ? render(pic, q, b, size: nil, space: .sRGB, stride: 4) : automatic(pic, q, h.profile, h.neutral, print: print, crop: b, edge: eng.filmEdge(cache)), rot: rot)?.framed(framing); let jpeg = !live ? im?.jpegData(compressionQuality: 0.82) : nil; if let jpeg { try? jpeg.write(to: URL(fileURLWithPath: file)) }; DispatchQueue.main.async { p.thumb = im; if shouldUpload, let jpeg, !p.roll.gone { p.thumbUploadedVersion = ver; p.roll.previews[name] = jpeg; p.roll.previewRot[name] = rot; p.roll.previewTags[name] = nil; Task { try? await SyncClient.uploadThumb(rollId: rollId, name: name, jpeg: im?.level.jpegData(compressionQuality: 0.82) ?? jpeg, rot: rot) } } } } } }
  // MARK: edits
  func prepare(_ l: [Photo], _ s: Obj) { let ids = l.compactMap(\.eid); for p in l { p.s.merge(s); redraw(p) }; engine.prepare(ids, s); l.forEach(keep) }
  func rotate(_ l: [Photo]) { for p in l { p.rot = (p.rot + 1) & 3; p.roll.turned.insert(p.name); if let i = p.eid { engine.rotate(i, p.rot) }; redraw(p); keep(p) }; for r in Set(l.map(\.roll)) { upright(r) } }
  func pickBorder(_ p: Photo, _ x: Double, _ y: Double, all: Bool) { guard let i = p.eid else { return }; Task { @MainActor in do { let s = try await engine.pickWhite(i, x, y), l = all ? p.roll.photos.filter { $0.shot != nil } : [p]; prepare(l, s); UIImpactFeedbackGenerator(style: .medium).impactOccurred(); say("White balance \(Int(num(s, "Temperature"))) K, tint \(Int(num(s, "Tint")))" + (l.count > 1 ? " for \(l.count) photos" : "")) } catch { say(error.localizedDescription) } } }
  func convert(_ l: [Photo], active: Photo) {
    let ids = l.compactMap(\.eid)
    guard !ids.isEmpty, let a = active.eid, !plugBusy, !editingFilm else { return }
    if engineMode == .builtin || !pluginReady {
      startFilmLab(l, active: active)
      return
    }
    convertSet = l; plugBusy = true; progress = "Opening Negative Lab Pro…"; Keeper.shared.work("plug", true)
    Task { @MainActor in await engine.select(ids, active: a); engine.menu("NegativeV3.lua") }
  }
  func startFilmLab(_ l: [Photo], active: Photo) {
    let ready = l.filter { $0.eid != nil }
    guard !ready.isEmpty else { return }
    convertSet = ready
    let session = FilmLabSession(photos: ready)
    filmLabSession = session
    plugBusy = true
    progress = ready.count > 1 ? "Reading \(ready.count) negatives…" : "Reading the negative…"
    Task { @MainActor in
      defer { plugBusy = false; progress = "" }
      for p in ready {
        guard filmLabSession === session, let id = p.eid else { return }
        var recipe = p.filmLab ?? FilmLab.Recipe()
        if recipe.analysis == nil {
          do {
            recipe.analysis = try await engine.analyzeNegative(id, borderBuffer: recipe.borderBuffer)
          } catch {
            say("\(p.name): \(error.localizedDescription)")
            continue
          }
        }
        // an edit made before Film Lab 2 stays as it was until the user switches it
        if p.filmLab == nil { p.filmLab = recipe } else { updateFilmLab(p, recipe: recipe) }
      }
      await learnFilm(ready.filter { session.backups[$0.id]?.recipe == nil && $0.filmLab != nil })
      if current == nil || !ready.contains(current!) { current = active }
    }
  }
  /// Film Lab 2: learn the film from these photos and their neighbours, and give each of these its print.
  /// Sliders already set on a photo are kept.
  @MainActor func learnFilm(_ l: [Photo]) async {
    guard let session = filmLabSession, let roll = l.first?.roll else { return }
    let want = Set(l.map(\.id))
    let parts = Dictionary(roll.films.flatMap { part in part.names.map { ($0, part.id) } }, uniquingKeysWith: { a, _ in a })
    let groups = Dictionary(grouping: l) { parts[$0.name] ?? "" }
    if groups.count > 1 {
      for group in groups.values { guard filmLabSession === session else { return }; await learnFilm(group) }
      return
    }
    let section = groups.keys.first ?? ""
    let use = roll.photos.filter { $0.eid != nil && (parts[$0.name] ?? "") == section }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    var scans: [(NFScan, Int32)] = [], times: [Double] = [], from: [Photo] = []
    for (k, p) in use.enumerated() {
      guard filmLabSession === session, let id = p.eid else { return }
      progress = "Learning the film, photo \(k + 1) of \(use.count)…"
      do { scans.append(try await engine.scanFilm(id)); times.append(await engine.scanTime(id)); from.append(p) } catch { if want.contains(p.id) { say("\(p.name): \(error.localizedDescription)") } }
    }
    guard !scans.isEmpty else { return }
    let input = scans, when = times, library = scans.count <= 6 ? roll.films.first(where: { $0.id == section })?.names.compactMap { roll.seen[$0]?.print } ?? [] : []
    let r = await Task.detached(priority: .userInitiated) { filmPrints(input, times: when, known: input.count <= 6 ? FilmPrint.films(library) : []) }.value
    guard filmLabSession === session else { return }
    for (p, fresh) in zip(from, r.prints) where want.contains(p.id) {
      var q = fresh, recipe = p.filmLab ?? FilmLab.Recipe()
      if let old = recipe.print.flatMap(FilmPrint.init(text:)) { q.copyLook(from: old) }
      q.bw = recipe.filmType == .bw
      recipe.print = q.text
      updateFilmLab(p, recipe: recipe)
    }
  }
  /// the user tapped something that should be grey
  func pickGrey(_ p: Photo, _ x: Double, _ y: Double) { guard let id = p.eid, var recipe = p.filmLab, var q = recipe.print.flatMap(FilmPrint.init(text:)) else { return }
    let session = filmLabSession, version = p.version; Task { @MainActor in do { let sample = try await engine.filmColour(id, x, y); guard filmLabSession === session, p.version == version else { return }; q.grey(at: sample); recipe.print = q.text; updateFilmLab(p, recipe: recipe); UIImpactFeedbackGenerator(style: .medium).impactOccurred() } catch { say(error.localizedDescription) } } }
  // MARK: undo, while Film Lab is open
  /// which dodge or burn has its dots on the photo
  var lightAt: Int?
  private(set) var past: [String: [FilmLab.Recipe]] = [:]
  private(set) var next: [String: [FilmLab.Recipe]] = [:]
  @ObservationIgnored private var lastChange: (id: String, at: TimeInterval) = ("", 0)
  /// one step per movement of a slider: changes that follow each other quickly are one
  private func remember(_ p: Photo, before: FilmLab.Recipe?, after: FilmLab.Recipe) {
    guard filmLabSession != nil, let before, before != after, before.print != nil || after.print == nil else { return }
    let now = ProcessInfo.processInfo.systemUptime, same = lastChange.id == p.id && now - lastChange.at < 0.6; lastChange = (p.id, now)
    if same, past[p.id]?.isEmpty == false { return }
    past[p.id, default: []].append(before); if past[p.id]!.count > 60 { past[p.id]!.removeFirst() }
    if next[p.id] != nil { next[p.id] = nil }
  }
  func undoFilmLab(_ p: Photo) { guard let r = past[p.id]?.popLast(), let now = p.filmLab else { return }; next[p.id, default: []].append(now); show(p, r) }
  func redoFilmLab(_ p: Photo) { guard let r = next[p.id]?.popLast(), let now = p.filmLab else { return }; past[p.id, default: []].append(now); show(p, r) }
  private func show(_ p: Photo, _ r: FilmLab.Recipe) { let n = r.print.flatMap(FilmPrint.init(text:))?.tools.lights.count ?? 0; if let i = lightAt, i >= n { lightAt = nil }; lastChange = ("", 0); updateFilmLab(p, recipe: r, step: false); UISelectionFeedbackGenerator().selectionChanged() }
  func updateFilmLab(_ p: Photo, recipe: FilmLab.Recipe, step: Bool = true) {
    if step { remember(p, before: p.filmLab, after: recipe) }
    p.filmLab = recipe
    let dev = FilmLab.developSettings(for: recipe)
    guard !dev.keys.isEmpty else { return }
    var merged = p.s
    merged.merge(dev)
    if let q = recipe.print.flatMap(FilmPrint.init(text:)) { q.write(to: &merged) } else if merged[FilmPrint.key] != nil { merged[FilmPrint.key] = "" }
    p.s = merged
    p.done = Model.converted(flat(merged["ToneCurvePV2012Red"] ?? .null))
    redraw(p)
    if current === p { NotificationCenter.default.post(name: .redraw, object: p) }
    sendSoon(p)
  }
  // MARK: dust and hairs, tapped away
  enum DustTool { case dot, hair }
  /// what a tap on the photo does while the Repair tab's tool is on
  var dustTool: DustTool? { didSet { hairFrom = nil; if dustTool != nil { greyPick = false } } }
  /// radius on the screen, so zooming in makes it finer
  var dustSize = 14.0
  /// the first end of a hair
  var hairFrom: CGPoint?
  func tapDust(_ p: Photo, _ at: CGPoint, perPoint: Double) {
    guard let tool = dustTool, let h = p.shot, h.w > 0, perPoint > 0 else { return }
    var marks = DustMarks(p.s)
    let x = min(1, max(0, at.x)), y = min(1, max(0, at.y))
    if hairFrom == nil, let i = marks.hit(x, y, tall: Double(h.h) / Double(h.w)) {
      marks.list.remove(at: i)
    } else if tool == .hair, hairFrom == nil {
      hairFrom = CGPoint(x: x, y: y); UISelectionFeedbackGenerator().selectionChanged(); return
    } else {
      let from = hairFrom ?? CGPoint(x: x, y: y); hairFrom = nil
      guard marks.list.count < DustMarks.most else { say("One photo can have \(DustMarks.most) marks"); return }
      marks.list.append(.init(x: from.x, y: from.y, x2: x, y2: y, r: min(DustMarks.widest, dustSize * perPoint)))
    }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    setDust(p, marks)
  }
  func setDust(_ p: Photo, _ marks: DustMarks) {
    var s = p.s; marks.write(to: &s); p.s = s
    redraw(p)
    if current === p { NotificationCenter.default.post(name: .redraw, object: p) }
    sendSoon(p)
  }
  // MARK: edits on the way: the other devices see a photo change before Apply
  @ObservationIgnored private var unsent = Set<Photo>()
  /// how a photo was before the first unfinished edit was sent, for Cancel
  @ObservationIgnored private var original: [String: String] = [:]
  /// Waits until the sliders rest, so nothing extra happens while a finger moves.
  private func sendSoon(_ p: Photo) {
    guard filmLabSession != nil, canSync, !Model.testing, !p.roll.gone, syncable(p.roll.id) else { return }
    unsent.insert(p)
    midEditTask?.cancel()
    midEditTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 650_000_000)
      if !Task.isCancelled { await sendUnfinished() }
    }
  }
  @MainActor private func sendUnfinished() async {
    guard let session = filmLabSession else { return }
    let list = unsent.filter { $0.eid != nil && !$0.roll.gone && session.backups[$0.id] != nil }
    unsent.removeAll()
    // the engine gets the settings too, so what is sent is the whole edit and an export there looks the same
    let before = await engine.snap(list.filter { original[$0.id] == nil }.compactMap(\.eid))
    guard filmLabSession === session else { return }
    for p in list { if let id = p.eid, original[p.id] == nil { original[p.id] = before[id] } }
    let ready = list.filter { original[$0.id] != nil }
    for p in ready { if let id = p.eid { engine.prepare([id], p.s) } }
    let after = await engine.snap(ready.compactMap(\.eid))
    guard filmLabSession === session else { return }
    var rolls: [Roll: [String]] = [:]
    for p in ready where !p.roll.gone {
      guard let id = p.eid, let snap = after[id] else { continue }
      let r = p.roll, stamp = max(Model.stamp, (r.saved[p.name]?.updatedAt ?? 0) + 1)
      p.snap = snap
      r.saved[p.name] = (p.rot, snap, p.framing, p.versions, p.filmLab, stamp)
      r.updatedAt = max(r.updatedAt, stamp)
      rolls[r, default: []].append(p.name)
    }
    for (r, names) in rolls { writeLocalMetadata(r); await pushPhotos(r, names) }
  }
  func copyCurrentFilmLook(_ p: Photo) {
    guard let r = p.filmLab else { say("No Film Lab look to copy"); return }
    copiedFilmLook = r
    say("Copied Film Lab look")
  }
  func pasteFilmLook(to p: Photo) {
    guard let src = copiedFilmLook else { say("Copy a Film Lab look first"); return }
    var r = p.filmLab ?? FilmLab.Recipe()
    r.applyLook(from: src)
    updateFilmLab(p, recipe: r)
    if filmLabSession == nil { if let id = p.eid { engine.prepare([id], p.s) }; keep(p) }
    say("Pasted Film Lab look")
  }
  @MainActor func reanalyzeFilmLab(_ p: Photo) async {
    guard let id = p.eid else { return }
    var recipe = p.filmLab ?? FilmLab.Recipe()
    do {
      recipe.analysis = try await engine.analyzeNegative(id, borderBuffer: recipe.borderBuffer)
      updateFilmLab(p, recipe: recipe)
      if recipe.print != nil { plugBusy = true; defer { plugBusy = false; progress = "" }; await learnFilm([p]) }
    } catch {
      say(error.localizedDescription)
    }
  }
  func syncFilmLabLook(from source: Photo) {
    guard let session = filmLabSession, let srcRecipe = source.filmLab else { return }
    for p in session.photos where p !== source {
      var r = p.filmLab ?? FilmLab.Recipe()
      r.applyLook(from: srcRecipe)
      updateFilmLab(p, recipe: r)
    }
    say("Synced Film Lab look to \(session.photos.count) photos")
  }
  /// photos converted with an earlier version move to the new colours: all that are open in Film Lab, sliders kept
  func renewFilmLab() {
    guard let session = filmLabSession else { return }; var n = 0
    for p in session.photos { guard var r = p.filmLab, var q = r.print.flatMap(FilmPrint.init(text:)), q.old else { continue }; q.renew(); r.print = q.text; updateFilmLab(p, recipe: r); n += 1 }
    say(n == 1 ? "New colours" : "New colours for \(n) photos")
  }
  /// print this photo like the one before (-1) or after (1) it on the roll
  func matchFilmLab(_ p: Photo, _ step: Int) {
    guard var r = p.filmLab, var q = r.print.flatMap(FilmPrint.init(text:)), let i = p.roll.photos.firstIndex(where: { $0 === p }) else { return }; let l = p.roll.photos
    guard l.indices.contains(i + step), let o = l[i + step].filmLab?.print.flatMap(FilmPrint.init(text:)) else { say(step < 0 ? "The photo before this one has no Film Lab 2 conversion" : "The photo after this one has no Film Lab 2 conversion"); return }
    let same = q.match(o); r.print = q.text; r.filmType = q.bw ? .bw : .color; updateFilmLab(p, recipe: r)
    say(same ? "Matched light, exposure and look" : "Another film: matched the look only")
  }
  func commitFilmLab() {
    guard let session = filmLabSession else { return }
    session.usedDrafts.forEach(ThumbnailDraft.forget) // it is part of the edit now, and must not be added twice
    midEditTask?.cancel(); unsent.removeAll(); original.removeAll()
    filmLabSession = nil
    for p in session.photos {
      if let id = p.eid { engine.prepare([id], p.s) }
      redraw(p)
      keep(p)
    }
  }
  func cancelFilmLab() {
    guard let session = filmLabSession else { return }
    midEditTask?.cancel(); unsent.removeAll()
    let sent = original; original.removeAll()
    filmLabSession = nil
    for p in session.photos {
      if let b = session.backups[p.id] {
        p.s = b.settings
        p.filmLab = b.recipe
        p.done = b.done
        redraw(p)
        // the other devices already have the unfinished edit: put the engine back and send that
        if let id = p.eid, let snap = sent[p.id] { Task { @MainActor in try? await engine.restoreEdit(id, snap, rotation: p.rot); keep(p) } }
      }
    }
    if let cur = current { NotificationCenter.default.post(name: .redraw, object: cur) }
  }
  func activate(_ p: Photo) { if let i = p.eid { engine.call("LR.catalog.active=LR.catalog.photos[\(i)]") } }
  // MARK: saving: names and edits of a roll in one file
  @ObservationIgnored private var changed = Set<Photo>()
  @ObservationIgnored private var capturing = Set<Photo>()
  func hasPendingEdit(_ p: Photo) -> Bool {
    changed.contains(p) || capturing.contains(p) || (editingFilm && (current === p || convertSet.contains(p)))
  }
  func keep(_ p: Photo) { guard !p.roll.gone else { return }; changed.insert(p); let r = p.roll; guard saving[r.id] == nil else { return }; saving[r.id] = Task { @MainActor in repeat { try? await Task.sleep(nanoseconds: 700_000_000) } while editingFilm /* what the editor shows before Apply or Cancel is not kept */; saving[r.id] = nil; await save(r) } }
  @MainActor func save(_ r: Roll) async {
    guard !r.gone else { return }
    let pending = changed.filter { $0.roll == r && $0.eid != nil && !capturing.contains($0) }
    changed.subtract(pending)
    capturing.formUnion(pending)
    defer { capturing.subtract(pending) }
    let snapshots = await engine.snap(pending.compactMap(\.eid))
    guard !r.gone else { return }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    var touched = false
    for p in pending where r.photos.contains(p) {
      guard let id = p.eid, let t = snapshots[id] else { changed.insert(p); continue }
      // A restored edit also triggers a settings event. Do not send it back as a new edit.
      if let old = r.saved[p.name], old.snap == t, old.rot == p.rot, old.framing == p.framing,
         old.versions.map(\.id) == p.versions.map(\.id), old.filmLab == p.filmLab { continue }
      let stamp = max(now, (r.saved[p.name]?.updatedAt ?? 0) + 1)
      p.snap = t
      r.saved[p.name] = (p.rot, t, p.framing, p.versions, p.filmLab, stamp)
      r.updatedAt = max(r.updatedAt, stamp)
      touched = true
    }
    writeLocalMetadata(r)
    if touched { pushRollToServer(r) }
  }
  @MainActor func flush() async { guard !editingFilm else { return }; for r in Set(changed.map(\.roll)) { await save(r) } }
  func writeLocalMetadata(_ r: Roll) { guard !r.gone else { return }; var o = Obj(); for k in r.saved.keys.sorted() { let v = r.saved[k]!; var entry: Obj = ["rot": J(v.rot), "turned": .bool(r.turned.contains(k)), "snap": v.snap.map { .str($0) } ?? .null,
        "angle": .num(v.framing.angle), "stretch": .num(v.framing.stretch), "updatedAt": .num(Double(v.updatedAt))]
      if !v.versions.isEmpty, let data = try? JSONEncoder().encode(v.versions) {
        entry["versions"] = .str(String(decoding: data, as: UTF8.self))
      }
      if let fl = v.filmLab, let data = try? JSONEncoder().encode(fl) {
        entry["filmLab"] = .str(String(decoding: data, as: UTF8.self))
      }
      r.seen[k]?.write(to: &entry); o[k] = .obj(entry) }; for (k, t) in r.removed { o[k] = .obj(["deletedAt": .num(Double(t)), "updatedAt": .num(Double(t))]) }; do { try Data(J.obj(["id": .str(r.id), "name": .str(r.name), "nameUpdatedAt": .num(Double(r.nameUpdatedAt)), "updatedAt": .num(Double(r.updatedAt)), "films": .obj(r.filmObj), "filmsUpdatedAt": .num(Double(r.filmNamesAt)), "photos": .obj(o)]).text.utf8).write(to: URL(fileURLWithPath: Model.dir("d/s/\(r.id).json")), options: .atomic) } catch { say("Your edits could not be saved: " + error.localizedDescription) } }
  @MainActor func saveVersion(_ p: Photo, name: String) async throws {
    guard !editingFilm, let id = p.eid, let snap = await engine.snap([id])[id],
          !editingFilm, !p.roll.gone else { throw Fail("Finish editing before saving a version.") }
    p.versions.append(EditVersion(name: name, snap: snap, settings: J.obj(p.s).text, rotation: p.rot, framing: p.framing, filmLab: p.filmLab))
    keep(p)
    await save(p.roll)
  }
  @MainActor func restoreVersion(_ v: EditVersion, to p: Photo) async throws {
    guard !editingFilm, let id = p.eid, p.versions.contains(where: { $0.id == v.id }) else { throw Fail("Version unavailable") }
    try await engine.restoreEdit(id, v.snap, rotation: v.rotation)
    p.rot = v.rotation
    p.framing = v.framing
    p.filmLab = v.filmLab
    redraw(p)
    keep(p)
    await save(p.roll)
  }
  func rename(_ r: Roll, _ n: String) { let t = n.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { r.name = String(t.prefix(60)); r.nameUpdatedAt = max(r.nameUpdatedAt + 1, Int64(Date().timeIntervalSince1970 * 1000)); r.updatedAt = max(r.updatedAt, r.nameUpdatedAt); writeLocalMetadata(r); pushRollToServer(r) } }
  func delete(_ r: Roll) { pauseDownloads(r); r.gone = true; if path.contains(.roll(r)) { path = [] }; if current?.roll == r { current = nil }; for p in r.photos { if let i = p.eid { engine.remove(i); byID[i] = nil }; GPU.shared?.drop(p.id) }; rolls.removeAll { $0 == r }; for d in ["s/\(r.id).json", "raw/\(r.id)", "c/\(r.id)", "out/\(r.id)", "p/\(r.id).json", "p/\(r.id)-v2.json", "p/\(r.id)-v3.json", "r/\(r.id).json"] { try? FileManager.default.removeItem(atPath: Model.dir("d/" + d)) } }
  /// takes a photo off this device
  func discard(_ p: Photo) { let r = p.roll; if current == p { let k = r.photos.firstIndex(of: p) ?? 0, l = r.photos.count > 1 ? r.photos[k + 1 < r.photos.count ? k + 1 : k - 1] : nil; current = l; if l == nil, path.last == .editor(r) { path.removeLast() } }; if let i = p.eid { engine.remove(i); byID[i] = nil }; changed.remove(p); r.photos.removeAll { $0 == p }; GPU.shared?.drop(p.id); try? FileManager.default.removeItem(atPath: p.src.file); for e in ["json", "s", "t", "jpg", "film1", "film2"] { try? FileManager.default.removeItem(atPath: p.src.cache + "." + e) } }
  func remove(_ p: Photo) { let r = p.roll; if r.photos.count <= 1, r.ghosts.isEmpty { return deleteEverywhere(r) }; discard(p); r.removed[p.name] = max(Model.stamp, (r.saved[p.name]?.updatedAt ?? 0) + 1); r.saved[p.name] = nil; r.updatedAt = Model.stamp; tally(r); writeLocalMetadata(r); pushRollToServer(r) }
  // MARK: what the engine says
  func say(_ t: String) { toast = t; toastTask?.cancel(); toastTask = Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(2.5e9 + Double(t.count) * 4e7)); if !Task.isCancelled { toast = nil } } }
  private(set) var lastError = ""
  private func on(_ e: Event) { switch e { case .toast(let t): say(t); case .error(let t): lastError = t; say(t); measure("error", ["text": .str(t)])
    case .progress(let t): progress = t; case .busy(let b): plugBusy = b; if !b { progress = ""; if windows.isEmpty { Keeper.shared.work("plug", false) } }
    case .select(let i): if let p = byID[i], current != nil, current != p { current = p }
    case .open(let u): if let l = URL(string: u), l.scheme == "https" { ask("Open a web page?", u, [("Open", false, { UIApplication.shared.open(l) }), ("Cancel", true, {})]) }
    case .settings(let i, let s): if let p = byID[i] { if filmLabSession?.backups[p.id] != nil { return /* our own unfinished edit coming back; the sliders may have moved on */ }; took(p, s); keep(p); if current === p { NotificationCenter.default.post(name: .redraw, object: p) } } else { early[i] = s }
    case .window(let j): let w = PlugWindow(j, engine); if let l = windows.last, l.closed { windows[windows.count - 1] = w } else { windows.append(w) }; progress = ""; case .update(let l): windows.last { !$0.closed }?.update(l)
    /* the plug-in often closes its window only to open it again with new controls: wait a moment, so nothing jumps */
    case .closeWindow: guard let w = windows.last else { return }; w.closed = true; if windows.count > 1 { windows.removeLast() } else { closing(w) }
    case .ask(let j): let id = j["id"].string ?? "", l = j["labels"].array ?? [], b = j["buttons"].array ?? []; ask(j["title"].string ?? "", j["text"].string ?? "", zip(l, b).map { t, v in (t.string ?? "OK", v.string == "cancel", { self.engine.answer(id, v) }) })
    case .allow(let i, let h): ask("Let the plug-in use the internet?", "It wants to reach \(h). The request goes through your mini PC.", [("Allow", false, { self.engine.allowed(i, true) }), ("Not now", true, { self.engine.allowed(i, false) })]) } }
  @ObservationIgnored private(set) var asked = 0
  private func closing(_ w: PlugWindow) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in guard let i = windows.firstIndex(where: { $0 === w }) else { return }; if plugBusy { return closing(w) }; windows.remove(at: i); if windows.isEmpty { managing = false; Keeper.shared.work("plug", false); convertSet.forEach(redraw) } } }
  func ask(_ t: String, _ x: String, _ b: [(String, Bool, () -> Void)]) { asked += 1; let a = UIAlertController(title: t, message: x, preferredStyle: .alert); for (n, cancel, f) in b { a.addAction(UIAlertAction(title: n, style: cancel ? .cancel : .default) { _ in f() }) }; if let first = a.actions.first(where: { $0.style == .default }) { a.preferredAction = first }; Pickers.shared.show(a) }
  @MainActor func report() async -> Bool { let r = lastError + "\n" + UIDevice.current.systemVersion + "\n" + (await engine.report()), b = Data(r.utf8.suffix(90000)); return (try? await engine.net.run { Reply.post("/log", b).code == 200 }) ?? false } }
extension Notification.Name { static let redraw = Notification.Name("redraw"), tool = Notification.Name("tool") }
extension Obj { func only(_ l: [String]) -> Obj { var o = Obj(); for k in l { o[k] = self[k] }; return o }
  /// quick check that nothing changed: same text
  func same(_ o: Obj) -> Bool { J.obj(self).text == J.obj(o).text } }
extension UIImage { /// turned for real, for readers that do not look at the note in the file
  var level: UIImage { if imageOrientation == .up { return self }; let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true; return UIGraphicsImageRenderer(size: size, format: f).image { _ in draw(in: CGRect(origin: .zero, size: size)) } }
  convenience init?(pixels p: Pixels, rot: Int = 0) { guard let c = CGImage.rgbx(p.a, p.w, p.h, 8, CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }; self.init(cgImage: c, scale: 1, orientation: [.up, .right, .down, .left][rot & 3]) } }
/// While something is being loaded, converted, downloaded or written, keeps the app alive behind other apps via silent audio.
final class Keeper { static let shared = Keeper(); private var on = Set<String>(), quiet: AVAudioPlayer?
  func work(_ k: String, _ b: Bool) {
    if b { on.insert(k) } else { on.remove(k) }
    if on.isEmpty {
      quiet?.pause()
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    } else {
      play()
    }
  }
  private func play() {
    if quiet == nil {
      let n = 8000; var w = Data("RIFF".utf8); w.le32(36 + n); w += Data("WAVEfmt ".utf8); w.le32(16); w.le16(1); w.le16(1); w.le32(8000); w.le32(8000); w.le16(1); w.le16(8); w += Data("data".utf8); w.le32(n); w += Data(repeating: 128, count: n)
      quiet = try? AVAudioPlayer(data: w); quiet?.numberOfLoops = -1
      try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
      NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [self] note in
        let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        if typeRaw == AVAudioSession.InterruptionType.ended.rawValue, !on.isEmpty {
          try? AVAudioSession.sharedInstance().setActive(true)
          quiet?.play()
        }
      }
    }
    if quiet?.isPlaying != true {
      try? AVAudioSession.sharedInstance().setActive(true)
      quiet?.play()
    }
  }
}
