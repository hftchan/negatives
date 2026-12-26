// Native HTTPS transport (URLSession for Tailscale Funnel public links without needing Tailscale VPN)
// + seamless two-way cross-device Roll & Edit Sync between iPhone, iPad, and the Mini PC central server.
import Foundation

/// C-callable synchronous URLSession bridge registered into net.c for `https://` servers (including secret path prefixes).
private let syncSession: URLSession = {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = 30
  cfg.timeoutIntervalForResource = 3600
  cfg.waitsForConnectivity = false
  return URLSession(configuration: cfg)
}()

private func swiftHttpRequest(_ methodPtr: UnsafePointer<CChar>?, _ urlPtr: UnsafePointer<CChar>?, _ bodyPtr: UnsafePointer<CChar>?, _ bodyLen: Int) -> NRReply {
  var reply = NRReply(p: nil, n: 0, code: 0)
  guard let methodPtr, let urlPtr, let url = URL(string: String(cString: urlPtr)) else { return reply }
  var req = URLRequest(url: url)
  req.httpMethod = String(cString: methodPtr)
  req.cachePolicy = .reloadIgnoringLocalCacheData
  if let bodyPtr, bodyLen > 0 {
    req.httpBody = Data(bytes: bodyPtr, count: bodyLen)
  }
  let sem = DispatchSemaphore(value: 0)
  var outData: Data?
  var statusCode = 0
  let task = syncSession.dataTask(with: req) { data, response, _ in
    if let http = response as? HTTPURLResponse {
      statusCode = http.statusCode
      outData = data ?? Data()
    }
    sem.signal()
  }
  task.resume()
  guard sem.wait(timeout: .now() + 90) == .success else { task.cancel(); return reply }
  guard statusCode > 0, let data = outData else { return reply }
  let buf = malloc(data.count + 1)?.assumingMemoryBound(to: CChar.self)
  guard let buf else { return reply }
  data.withUnsafeBytes { raw in
    if let base = raw.baseAddress, data.count > 0 { memcpy(buf, base, data.count) }
  }
  buf[data.count] = 0
  reply.p = buf
  reply.n = data.count
  reply.code = Int32(statusCode)
  return reply
}

private func swiftFileDownload(_ urlPtr: UnsafePointer<CChar>?, _ toPtr: UnsafePointer<CChar>?) -> Int32 {
  guard let urlPtr, let toPtr, let url = URL(string: String(cString: urlPtr)) else { return 0 }
  let dest = URL(fileURLWithPath: String(cString: toPtr))
  let part = URL(fileURLWithPath: dest.path + ".part")
  var ok: Int32 = 0
  let sem = DispatchSemaphore(value: 0)
  let task = syncSession.downloadTask(with: url) { tmp, response, err in
    defer { sem.signal() }
    guard err == nil, let tmp, let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? fm.removeItem(at: part)
      try fm.moveItem(at: tmp, to: part)
      try? fm.removeItem(at: dest)
      try fm.moveItem(at: part, to: dest)
      ok = 1
    } catch {
      try? fm.removeItem(at: part)
    }
  }
  task.resume()
  guard sem.wait(timeout: .now() + 1800) == .success else { task.cancel(); return 0 }
  return ok
}

enum SyncClient {
  private static var installed = false
  static func installTransport() {
    guard !installed else { return }
    installed = true
    nr_net_set_http(swiftHttpRequest, swiftFileDownload)
  }

  /// Plain http goes through net.c. iOS refuses it in URLSession for Tailscale's 100.x addresses.
  private static let sockets = DispatchQueue(label: "sync.http", attributes: .concurrent)
  private static func blocking<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { next in
      sockets.async { next.resume(with: Result { try work() }) }
    }
  }
  private static func address(_ path: String) throws -> (url: URL, plain: Bool) {
    guard nr_net_is_offline() == 0 else { throw Fail("Turn off Offline Mode first.") }
    let base = String(cString: nr_net_server())
    guard !base.isEmpty, let url = URL(string: base + path) else { throw Fail("Set the mini PC address in Settings first.") }
    return (url, base.hasPrefix("http://"))
  }
  private static let unreachable = "The mini PC could not be reached. If its address starts with http, Tailscale has to be on."

  static func request(method: String = "GET", path: String, body: Data? = nil, timeout: TimeInterval = 30) async throws -> (Int, Data) {
    let (url, plain) = try address(path)
    if plain {
      return try await blocking {
        let reply = (body ?? Data()).withUnsafeBytes {
          nr_net_ask(method, path, $0.bindMemory(to: CChar.self).baseAddress, $0.count, Int32(min(timeout, 8) * 1000))
        }
        defer { free(reply.p) }
        guard reply.code > 0 else { throw Fail(unreachable) }
        return (Int(reply.code), reply.p.map { Data(bytes: $0, count: reply.n) } ?? Data())
      }
    }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    req.httpMethod = method
    req.httpBody = body
    if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let (data, response) = try await syncSession.data(for: req)
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
  }

  /// Sends one original without reading it into memory.
  static func uploadRaw(rollId: String, name: String, fileURL: URL) async throws {
    let path = "/sync/raw?roll=\(enc(rollId))&name=\(enc(name))"
    let (url, plain) = try address(path)
    let code: Int
    if plain {
      code = try await blocking { Int(nr_net_upload(path, fileURL.path)) }
    } else {
      var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
      req.httpMethod = "POST"
      req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
      code = (try await syncSession.upload(for: req, fromFile: fileURL).1 as? HTTPURLResponse)?.statusCode ?? 0
    }
    // 409: another device has already sent this photo
    guard code == 200 || code == 409 else { throw Fail(code == 0 ? unreachable : "\(name) could not be sent (\(code)).") }
  }

  static func downloadRaw(rollId: String, name: String, to destURL: URL) async throws {
    try await download(path: "/sync/raw?roll=\(enc(rollId))&name=\(enc(name))", to: destURL)
  }

  /// Fetches a file; tries three times, and only a complete file gets its final name.
  static func download(path: String, to destURL: URL, sample: Bool = false, progress: (@Sendable (Int64) -> Void)? = nil) async throws {
    var problem: Error = Fail(unreachable)
    for attempt in 0..<3 {
      if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000) }
      do { return try await downloadOnce(path: path, to: destURL, sample: sample, progress: progress) }
      catch let e as Refused { throw Fail(e.text) }
      catch { problem = error }
    }
    throw problem
  }
  private struct Refused: Error { let text: String }

  private static func downloadOnce(path: String, to destURL: URL, sample: Bool, progress: (@Sendable (Int64) -> Void)?) async throws {
    let (url, plain) = try address(path)
    let fm = FileManager.default, folder = destURL.deletingLastPathComponent()
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let part = folder.appendingPathComponent("." + UUID().uuidString)
    defer { try? fm.removeItem(at: part); try? fm.removeItem(atPath: part.path + ".part") }
    if plain {
      let watch = progress.map { report in
        Task.detached {
          while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000)
            var st = stat()
            if stat(part.path + ".part", &st) == 0 { report(Int64(st.st_size)) }
          }
        }
      }
      defer { watch?.cancel() }
      guard try await blocking({ nr_net_file(path, part.path) }) == 1 else { throw Fail(unreachable) }
    } else {
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      let code: Int = try await withCheckedThrowingContinuation { next in
        let watch = Locked(nil as NSKeyValueObservation?)
        let task = syncSession.downloadTask(with: request) { tmp, response, error in
          watch.use { $0?.invalidate(); $0 = nil }
          next.resume(with: Result { () -> Int in
            if let error { throw error }
            guard let tmp, let http = response as? HTTPURLResponse else { throw Fail(unreachable) }
            guard http.statusCode == 200 else { return http.statusCode }
            try fm.moveItem(at: tmp, to: part)
            let size = try part.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard http.expectedContentLength < 0 || Int64(size) == http.expectedContentLength else { throw Fail("The download was cut short.") }
            return 200
          })
        }
        if let progress {
          let seen = task.observe(\.countOfBytesReceived) { t, _ in progress(t.countOfBytesReceived) }
          watch.use { $0 = seen }
        }
        task.resume()
      }
      guard code == 200 else {
        throw Refused(text: code == 404 ? "The mini PC does not have this photo, or its address is not right." : "The mini PC answered with error \(code).")
      }
    }
    let bytes = try part.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard bytes > 0 else { throw Fail("The download was empty.") }
    if sample {
      let file = try FileHandle(forReadingFrom: part)
      defer { try? file.close() }
      guard bytes > 1 << 20, try file.read(upToCount: 15) == Data("FUJIFILMCCD-RAW".utf8) else {
        throw Fail("The mini PC returned an invalid sample photo.")
      }
    }
    try? fm.removeItem(at: destURL)
    try fm.moveItem(at: part, to: destURL)
  }
}

// MARK: - Rolls and edits on every device
extension Model {
  /// The self-test may only touch its own roll, and every other device leaves that one alone.
  func syncable(_ id: String) -> Bool {
    guard id.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,79}$"#, options: .regularExpression) != nil else { return false }
    return Model.testing ? id == "synctest" : id != "selftest" && id != "synctest"
  }
  var canSync: Bool { !offlineMode && !server.isEmpty && (!Model.testing || syncTesting) }
  static var stamp: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  /// Everything the mini PC keeps about one roll, except its originals.
  func rollSyncPayload(_ r: Roll) -> Obj {
    var photos = Obj()
    for name in Set(r.saved.keys).union(r.photos.map(\.name)).sorted() {
      let v = r.saved[name]
      var entry: Obj = [
        "versions": .null, "filmLab": .null,
        "rot": J(v?.rot ?? 0),
        "snap": (v?.snap).map { .str($0) } ?? .null,
        "angle": .num(v?.framing.angle ?? 0),
        "stretch": .num(v?.framing.stretch ?? 0),
        "updatedAt": .num(Double(v?.updatedAt ?? 0)),
      ]
      if let list = v?.versions, !list.isEmpty, let data = try? JSONEncoder().encode(list) {
        entry["versions"] = .str(String(decoding: data, as: UTF8.self))
      }
      if let recipe = v?.filmLab, let data = try? JSONEncoder().encode(recipe) {
        entry["filmLab"] = .str(String(decoding: data, as: UTF8.self))
      }
      photos[name] = .obj(entry)
    }
    for (name, t) in r.removed { photos[name] = .obj(["deletedAt": .num(Double(t)), "updatedAt": .num(Double(t))]) }
    return [
      "id": .str(r.id),
      "name": .str(r.name),
      "updatedAt": .num(Double(max(r.updatedAt, 1))),
      "nameUpdatedAt": .num(Double(r.nameUpdatedAt)),
      "photos": .obj(photos),
    ]
  }

  /// Quietly sends one roll's edits, and any originals the mini PC does not have yet.
  @discardableResult func pushRollToServer(_ r: Roll) -> Task<Bool, Never>? {
    guard canSync, !r.gone, syncable(r.id) else { return nil }
    if let active = r.upload {
      r.uploadAgain = true
      return active
    }
    let destination = server
    Keeper.shared.work("push-" + r.id, true)
    let task = Task { @MainActor in
      defer { r.upload = nil; Keeper.shared.work("push-" + r.id, false) }
      repeat {
        r.uploadAgain = false
        guard !r.gone, server == destination, canSync else { return false }
        do {
          let payload = Data(J.obj(rollSyncPayload(r)).text.utf8)
          let (code, data) = try await SyncClient.request(method: "POST", path: "/sync/roll?id=" + enc(r.id), body: payload)
          guard code == 200, !r.gone, server == destination, canSync else { return false }
          let merged = try J(parse: data)
          guard merged["id"].string == r.id, merged["photos"].object != nil else { return false }
          online = true
          applyMergedRoll(r, remote: merged)
          for photo in r.photos where !r.cloud.contains(photo.name) {
            guard !r.gone, server == destination, canSync else { return false }
            if r.uploadAgain { break } // an edit does not wait for the other originals
            guard r.photos.contains(photo) else { continue }
            try await SyncClient.uploadRaw(rollId: r.id, name: photo.name, fileURL: URL(fileURLWithPath: photo.src.file))
            r.cloud.insert(photo.name)
          }
        } catch { return false }
      } while r.uploadAgain
      return true
    }
    r.upload = task
    return task
  }

  func syncNow(verbose: Bool = false, originals: Bool = false) {
    Task { @MainActor in await syncAll(verbose: verbose, originals: originals) }
  }

  /// Both ways: rolls, edits and settings from the other devices come in, what changed here goes out.
  @MainActor @discardableResult func syncAll(verbose: Bool = false, originals: Bool = false) async -> Bool {
    guard canSync, !syncingRolls else { return false }
    syncingRolls = true
    syncIssue = nil
    defer { syncingRolls = false }
    func problem(_ text: String) -> Bool {
      syncIssue = text
      if verbose { say(text) }
      return false
    }
    do {
      await flush()
      let destination = server
      func stopped() -> Bool { server != destination || !canSync }
      let (code, data) = try await SyncClient.request(path: "/sync/rolls")
      if stopped() { return false }
      guard code == 200, let list = (try? J(parse: data))?["rolls"].array else {
        return problem("The mini PC did not list its rolls. Check its address in Settings.")
      }
      online = true
      var remote: [String: J] = [:]
      for item in list {
        guard let id = item["id"].string, syncable(id) else { continue }
        remote[id] = item
        let local = rolls.first { $0.id == id }
        if let gone = item["deletedAt"].number {
          deletedRolls[id] = nil
          if let r = local, Int64(gone) >= r.updatedAt, !r.photos.contains(where: hasPendingEdit) { delete(r) }
          continue
        }
        if let t = deletedRolls[id] {
          // deleted here while the mini PC could not be reached
          if Int64(item["updatedAt"].number ?? 0) <= t {
            _ = try await SyncClient.request(method: "POST", path: "/sync/delete?id=" + enc(id), body: Data())
            continue
          }
          deletedRolls[id] = nil
        }
        if let r = local {
          applyMergedRoll(r, remote: item)
        } else {
          let r = Roll(id, item["name"].string ?? id)
          applyMergedRoll(r, remote: item)
          rolls.append(r)
          writeLocalMetadata(r)
        }
      }
      sortRolls()
      for r in rolls where !r.ghosts.allSatisfy({ r.previews[$0] != nil }) && !r.previewsTried {
        if stopped() { return false }
        await fetchPreviews(r)
      }
      for case .roll(let r) in path { fetchIfSmall(r) }
      var unsent = 0
      for r in rolls where !r.gone && syncable(r.id) {
        let there = remote[r.id], photos = there?["photos"].object
        let news = there == nil || there?["deletedAt"].number != nil
          || Double(r.nameUpdatedAt) > (there?["nameUpdatedAt"].number ?? 0)
          || r.saved.contains { Double($1.updatedAt) > (photos?[$0]?["updatedAt"].number ?? -1) }
          || r.removed.contains { Double($1) > (photos?[$0]?["updatedAt"].number ?? -1) }
          || r.photos.contains { !r.cloud.contains($0.name) }
        if stopped() { return false }
        if let upload = r.upload ?? (news ? pushRollToServer(r) : nil), !(await upload.value), !r.gone { unsent += 1 }
      }
      if !Model.testing { try await PreferenceSync.sync() }
      if originals {
        fetchingAll = true
        stopDownloads = false
        defer { fetchingAll = false; downloadStatus = "" }
        for r in rolls where !r.gone && syncable(r.id) {
          if stopDownloads || stopped() { return false }
          downloadStatus = r.name
          if let task = fetchOriginals(r), !(await task.value) { return false }
        }
      }
      if unsent > 0 { return problem("Some photos were not sent yet. They are safe here; tap Sync to try again.") }
      lastSync = Date()
      if verbose { say("Everything is synced") }
      return true
    } catch {
      return problem("Sync did not finish. " + error.localizedDescription)
    }
  }
  /// Opening a roll also looks for edits from the other devices.
  func syncIfOld() { if !Model.testing, phase == .ready, lastSync.map({ Date().timeIntervalSince($0) > 20 }) ?? true { syncNow() } }
  func sortRolls() { rolls.sort { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) } }

  /// Takes over what is newer on the mini PC, photo by photo.
  @discardableResult func applyMergedRoll(_ r: Roll, remote: J) -> Bool {
    guard !r.gone else { return false }
    var changedAny = false
    let name = remote["name"].string ?? r.name
    let nameTime = Int64(remote["nameUpdatedAt"].number ?? remote["updatedAt"].number ?? 0)
    if !name.isEmpty, nameTime > r.nameUpdatedAt {
      r.nameUpdatedAt = nameTime
      r.name = name
      changedAny = true
    }
    r.updatedAt = max(r.updatedAt, Int64(remote["updatedAt"].number ?? 0))
    guard let photos = remote["photos"].object else { return changedAny }

    var cloud = Set<String>(), needsReload: [(Photo, String, Int)] = []
    let loaded = Dictionary(r.photos.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    for name in photos.keys where !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") {
      guard let v = photos[name] else { continue }
      if v["hasRaw"].bool == true { cloud.insert(name) }
      if let n = v["size"].number { r.sizes[name] = Int64(n) }
      let time = Int64(v["updatedAt"].number ?? 0), mine = r.saved[name]
      if let photo = loaded[name], hasPendingEdit(photo) { continue }
      if (v["deletedAt"].number ?? 0) > 0 {
        guard time > max(mine?.updatedAt ?? 0, r.removed[name] ?? 0) else { continue }
        if let p = loaded[name] { discard(p) }
        r.saved[name] = nil
        r.removed[name] = time
        changedAny = true
        continue
      }
      if let gone = r.removed[name] {
        guard time > gone else { continue }
        r.removed[name] = nil
      } else if let mine, time <= mine.updatedAt { continue }
      let rot = v["rot"].int ?? 0, snap = v["snap"].string
      let framing = Framing(angle: v["angle"].number ?? 0, stretch: v["stretch"].number ?? 0)
      let versions = v["versions"].string.flatMap { try? JSONDecoder().decode([EditVersion].self, from: Data($0.utf8)) } ?? []
      let filmLab = v["filmLab"].string.flatMap { try? JSONDecoder().decode(FilmLab.Recipe.self, from: Data($0.utf8)) }
      r.saved[name] = (rot, snap, framing, versions, filmLab, time)
      changedAny = true
      if let p = loaded[name] {
        let before = p.rot
        p.rot = rot
        p.framing = framing
        p.versions = versions
        p.filmLab = filmLab
        if let snap, snap != p.snap || rot != before {
          p.snap = snap
          p.done = Model.converted(snap)
          if p.eid != nil { needsReload.append((p, snap, rot)) }
        } else {
          redraw(p)
        }
      }
    }
    if r.cloud != cloud { r.cloud = cloud }
    tally(r)
    if changedAny { writeLocalMetadata(r) }
    if !needsReload.isEmpty {
      Task { @MainActor in
        for (p, snap, rot) in needsReload {
          guard let id = p.eid, p.snap == snap, !self.hasPendingEdit(p) else { continue }
          try? await self.engine.restoreEdit(id, snap, rotation: rot)
          self.redraw(p)
          if self.current === p { NotificationCenter.default.post(name: .redraw, object: p) }
        }
      }
    }
    return changedAny
  }

  // MARK: photos that are not on this device yet
  /// names the roll knows without having the original here
  func tally(_ r: Roll) {
    let here = Set(r.photos.map(\.name))
    let list = r.saved.keys.filter { !here.contains($0) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    guard r.ghosts != list else { return }
    if list.contains(where: { r.previews[$0] == nil }) { r.previewsTried = false }
    r.ghosts = list
  }
  private func previewFile(_ r: Roll) -> URL { URL(fileURLWithPath: Model.dir("d/p/" + r.id + ".json")) }
  func loadPreviews(_ r: Roll) {
    let file = previewFile(r)
    Task { @MainActor in
      let found = await Task.detached { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Data].self, from: $0) } }.value
      if let found, r.previews.isEmpty { r.previews = found }
    }
  }
  /// One small request for the whole roll: about 12 KB for each photo.
  @MainActor func fetchPreviews(_ r: Roll) async {
    guard canSync, let (code, data) = try? await SyncClient.request(path: "/sync/previews?roll=" + enc(r.id)), code == 200,
          let found = await Task.detached(operation: { try? JSONDecoder().decode([String: Data].self, from: data) }).value, !r.gone else { return }
    r.previewsTried = true
    r.previews = found
    let file = previewFile(r)
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
  }

  func missing(_ r: Roll) -> [String] { r.ghosts.filter(r.cloud.contains) }
  func missingBytes(_ r: Roll) -> Int64 { missing(r).reduce(0) { $0 + (r.sizes[$1] ?? 32_000_000) } }
  static func freeBytes() -> Int64 {
    let home = URL(fileURLWithPath: NSHomeDirectory())
    return (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max
  }
  /// One film is fetched when you open it. Anything much larger waits until you ask for it.
  func fetchIfSmall(_ r: Roll) { if !r.paused, missingBytes(r) < 1_600_000_000 { fetchOriginals(r) } }

  /// Fetches one original at once, or all that are missing. Two at a time.
  @discardableResult func fetchOriginals(_ r: Roll, first: String? = nil) -> Task<Bool, Never>? {
    guard canSync, !r.gone, syncable(r.id) else { return nil }
    if let first {
      guard r.cloud.contains(first), r.ghosts.contains(first) else { return nil }
      if r.waiting.contains(first) {
        if let i = r.queue.firstIndex(of: first) { r.queue.remove(at: i); r.queue.insert(first, at: 0) }
      } else {
        r.waiting.insert(first)
        r.queue.insert(first, at: 0)
      }
    } else {
      let more = missing(r).filter { !r.waiting.contains($0) }
      r.waiting.formUnion(more)
      r.queue += more
    }
    if let running = r.download { return running }
    guard !r.queue.isEmpty else { return nil }
    downloadingRolls.insert(r.id)
    let task = Task { @MainActor in await runDownloads(r) }
    r.download = task
    return task
  }
  func pauseDownloads(_ r: Roll) { r.paused = true; r.waiting.subtract(r.queue); r.queue = [] }
  func pauseAllDownloads() { stopDownloads = true; rolls.forEach(pauseDownloads) }

  @MainActor private func runDownloads(_ r: Roll) async -> Bool {
    let destination = server, folder = Model.dir("d/raw/" + r.id)
    var failures = 0, trouble: String?
    Keeper.shared.work("sync-" + r.id, true)
    await withTaskGroup(of: (String, String?).self) { group in
      func next() {
        guard !r.gone, canSync, server == destination, failures < 3, !r.queue.isEmpty else { return }
        guard Model.freeBytes() > 1_500_000_000 else { trouble = "This device is almost full, so the download stopped."; r.queue = []; return }
        let name = r.queue.removeFirst(), id = r.id
        group.addTask {
          do { try await SyncClient.downloadRaw(rollId: id, name: name, to: URL(fileURLWithPath: folder + "/" + name)); return (name, nil) }
          catch { return (name, error.localizedDescription) }
        }
      }
      next()
      next()
      for await (name, problem) in group {
        r.waiting.remove(name)
        if r.gone { try? FileManager.default.removeItem(atPath: folder); continue }
        if let problem {
          failures += 1
          trouble = problem
        } else if r.saved[name] == nil {
          try? FileManager.default.removeItem(atPath: folder + "/" + name) // deleted meanwhile
        } else {
          scan(r)
          if r.opened { loadLocalPhotos(r) }
          if r.openNext == name, path.last == .roll(r), let p = r.photos.first(where: { $0.name == name }) { r.openNext = nil; edit(p) }
        }
        if fetchingAll { downloadStatus = "\(r.name) · \(r.photos.count) of \(r.totalCount)" }
        next()
      }
    }
    r.queue = []
    r.waiting = []
    r.download = nil
    downloadingRolls.remove(r.id)
    Keeper.shared.work("sync-" + r.id, false)
    if let trouble, !r.gone { syncIssue = trouble; say(trouble) }
    return trouble == nil && !r.gone
  }

  // MARK: deleting
  /// Gone from every device. The mini PC moves the originals to its trash folder.
  func deleteEverywhere(_ r: Roll) {
    guard !server.isEmpty, syncable(r.id) else { return delete(r) }
    let id = r.id
    deletedRolls[id] = max(Model.stamp, r.updatedAt)
    delete(r)
    guard canSync else { return }
    Task { @MainActor in
      let reply = try? await SyncClient.request(method: "POST", path: "/sync/delete?id=" + enc(id), body: Data())
      if reply?.0 != 200 { say("It is deleted here. The other devices follow at the next sync.") }
    }
  }
  /// Photos that are safe on the mini PC leave this device; the roll and its edits stay.
  func removeDownloads(_ r: Roll) {
    r.paused = true
    for p in r.photos where r.cloud.contains(p.name) && r.saved[p.name] != nil && !hasPendingEdit(p) { discard(p) }
    tally(r)
    writeLocalMetadata(r)
    if !r.ghosts.allSatisfy({ r.previews[$0] != nil }) { Task { @MainActor in await fetchPreviews(r) } }
  }
}
