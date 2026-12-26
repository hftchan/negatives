// Native HTTPS transport (URLSession for Tailscale Funnel public links without needing Tailscale VPN)
// + seamless two-way cross-device Roll & Edit Sync between iPhone, iPad, and the Mini PC central server.
import Foundation

/// C-callable synchronous URLSession bridge registered into net.c for `https://` servers (including secret path prefixes).
private let syncSession: URLSession = {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = 20
  cfg.timeoutIntervalForResource = 600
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
  guard sem.wait(timeout: .now() + 25) == .success else { task.cancel(); return reply }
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
  guard sem.wait(timeout: .now() + 180) == .success else { task.cancel(); return 0 }
  return ok
}

enum SyncClient {
  private static var installed = false
  static func installTransport() {
    guard !installed else { return }
    installed = true
    nr_net_set_http(swiftHttpRequest, swiftFileDownload)
  }

  /// Async helper for JSON/API requests against the configured server (supports both http:// and https://.../token).
  static func request(method: String = "GET", path: String, body: Data? = nil, timeout: TimeInterval = 20) async throws -> (Int, Data) {
    let base = String(cString: nr_net_server())
    guard !base.isEmpty, nr_net_is_offline() == 0, let url = URL(string: base + path) else {
      throw Fail("Sync server unavailable")
    }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    req.httpMethod = method
    req.httpBody = body
    if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let (data, response) = try await syncSession.data(for: req)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    return (code, data)
  }

  /// Streams a local RAW file up to `/sync/raw?roll=...&name=...` without buffering into RAM.
  static func uploadRaw(rollId: String, name: String, fileURL: URL) async throws -> Bool {
    let base = String(cString: nr_net_server())
    guard !base.isEmpty, nr_net_is_offline() == 0,
          let url = URL(string: "\(base)/sync/raw?roll=\(enc(rollId))&name=\(enc(name))") else { return false }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
    req.httpMethod = "POST"
    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    let (_, response) = try await syncSession.upload(for: req, fromFile: fileURL)
    return (response as? HTTPURLResponse)?.statusCode == 200
  }

  /// Streams a remote RAW file down to `destURL` atomically.
  static func downloadRaw(rollId: String, name: String, to destURL: URL) async throws -> Bool {
    try await download(path: "/sync/raw?roll=\(enc(rollId))&name=\(enc(name))", to: destURL)
    return true
  }

  static func download(path: String, to destURL: URL, sample: Bool = false) async throws {
    let base = String(cString: nr_net_server())
    guard !base.isEmpty, nr_net_is_offline() == 0, let url = URL(string: base + path) else {
      throw Fail("Connect to the mini PC and turn off Offline Mode.")
    }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    let (tmp, response) = try await syncSession.download(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw Fail("Photo download failed (HTTP \(code)). Check the server address.") }
    let bytes = try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard bytes > 0, response.expectedContentLength < 0 || Int64(bytes) == response.expectedContentLength else {
      throw Fail("Incomplete download. Check the connection and retry.")
    }
    if sample {
      let file = try FileHandle(forReadingFrom: tmp)
      defer { try? file.close() }
      guard bytes > 1 << 20, try file.read(upToCount: 15) == Data("FUJIFILMCCD-RAW".utf8) else {
        throw Fail("The mini PC returned an invalid sample photo.")
      }
    }
    let fm = FileManager.default
    let part = destURL.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".part")
    try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: part) }
    try fm.moveItem(at: tmp, to: part)
    try fm.moveItem(at: part, to: destURL)
  }
}

// MARK: - Model Seamless Two-Way Sync
extension Model {
  /// Builds the JSON payload for one local roll matching `serve.mjs` `/sync/roll`.
  func rollSyncPayload(_ r: Roll) -> Obj {
    var photosObj = Obj()
    let allNames = Set(r.saved.keys).union(r.photos.map(\.name))
    for k in allNames.sorted() {
      let saved = r.saved[k]
      // Never attach uncommitted slider values to an older saved timestamp.
      let rot = saved?.rot ?? 0
      let snap = saved?.snap
      let framing = saved?.framing ?? Framing()
      let versions = saved?.versions ?? []
      let filmLab = saved?.filmLab
      let ts = saved?.updatedAt ?? 0
      var entry: Obj = [
        "versions": .null, "filmLab": .null,
        "rot": J(rot),
        "snap": snap.map { .str($0) } ?? .null,
        "angle": .num(framing.angle),
        "stretch": .num(framing.stretch),
        "updatedAt": .num(Double(ts)),
      ]
      if !versions.isEmpty, let data = try? JSONEncoder().encode(versions) {
        entry["versions"] = .str(String(decoding: data, as: UTF8.self))
      }
      if let fl = filmLab, let data = try? JSONEncoder().encode(fl) {
        entry["filmLab"] = .str(String(decoding: data, as: UTF8.self))
      }
      photosObj[k] = .obj(entry)
    }
    return [
      "id": .str(r.id),
      "name": .str(r.name),
      "updatedAt": .num(Double(max(r.updatedAt, 1))),
      "nameUpdatedAt": .num(Double(r.nameUpdatedAt)),
      "photos": .obj(photosObj),
    ]
  }

  /// Quietly pushes one roll's edits (and any local RAWs not yet on the server) to the Mini PC.
  @discardableResult func pushRollToServer(_ r: Roll) -> Task<Bool, Never>? {
    guard !Model.testing, !offlineMode, !server.isEmpty, !r.gone, r.id != "selftest" else { return nil }
    if let active = r.upload {
      r.uploadAgain = true
      return active
    }
    let destination = server
    let task = Task { @MainActor in
      defer { r.upload = nil }
      repeat {
        r.uploadAgain = false
        guard !r.gone, server == destination, !offlineMode else { return false }
        do {
          let payload = Data(J.obj(rollSyncPayload(r)).text.utf8)
          let (code, data) = try await SyncClient.request(method: "POST", path: "/sync/roll?id=" + enc(r.id), body: payload)
          guard code == 200, !r.gone, server == destination, !offlineMode else { return false }
          let merged = try J(parse: data)
          guard merged["id"].string == r.id, let remotePhotos = merged["photos"].object else { return false }
          online = true
          applyMergedRoll(r, remote: merged)
          for photo in r.photos where remotePhotos[photo.name]?["hasRaw"].bool != true {
            guard !r.gone, server == destination, !offlineMode,
                  try await SyncClient.uploadRaw(rollId: r.id, name: photo.name,
                                                 fileURL: URL(fileURLWithPath: photo.src.file)) else { return false }
          }
        } catch { return false }
      } while r.uploadAgain
      return true
    }
    r.upload = task
    return task
  }

  /// Full two-way metadata sync across all rolls: pulls new server rolls (metadata only until opened!) + newer edits from your other device, and pushes local rolls.
  func syncNow(verbose: Bool = false, originals: Bool = false) {
    guard !Model.testing, !offlineMode, !server.isEmpty, !syncingRolls else { return }
    syncingRolls = true
    syncIssue = nil
    Task { @MainActor in
      defer { syncingRolls = false }
      do {
        await flush()
        let destination = server
        let (code, data) = try await SyncClient.request(method: "GET", path: "/sync/rolls")
        guard server == destination, !offlineMode else { return }
        guard code == 200, let json = try? J(parse: data), let remoteList = json["rolls"].array else {
          syncIssue = "Could not fetch rolls. Check the mini PC address."
          if verbose { say(syncIssue!) }
          return
        }
        online = true
        var remoteById: [String: J] = [:]
        var updatedCount = 0
        for item in remoteList {
          guard let id = item["id"].string, id.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,79}$"#, options: .regularExpression) != nil, id != "selftest" else { continue }
          remoteById[id] = item
          if item["deletedAt"].number != nil { continue }
          if let existing = rolls.first(where: { $0.id == id }) {
            if applyMergedRoll(existing, remote: item) { updatedCount += 1 }
          } else {
            // Create a lightweight synced roll entry (RAWs download on demand when you open the roll!)
            let r = Roll(id, item["name"].string ?? id)
            r.updatedAt = Int64(item["updatedAt"].number ?? 0)
            r.remoteCount = item["photos"].object?.keys.count ?? 0
            applyMergedRoll(r, remote: item)
            rolls.append(r)
            updatedCount += 1
          }
        }
        rolls.sort { max($0.updatedAt, 0) > max($1.updatedAt, 0) || ($0.updatedAt == $1.updatedAt && $0.id > $1.id) }
        // Push any local rolls (including ones not yet on server or with newer local edits)
        for r in rolls where !r.gone && r.id != "selftest" {
          let remote = remoteById[r.id]
          if remote?["deletedAt"].number != nil { continue }
          let photos = remote?["photos"].object
          let needsPush = remote == nil || Double(r.nameUpdatedAt) > (remote?["nameUpdatedAt"].number ?? 0)
            || r.saved.contains { name, saved in Double(saved.updatedAt) > (photos?[name]?["updatedAt"].number ?? -1) }
            || r.photos.contains { photos?[$0.name]?["hasRaw"].bool != true }
          guard server == destination, !offlineMode else { return }
          if let upload = r.upload ?? (needsPush ? pushRollToServer(r) : nil) {
            guard await upload.value else {
              syncIssue = "Upload incomplete. Your edits are saved locally. Tap Sync to retry."
              if verbose { say(syncIssue!) }
              return
            }
            updatedCount += 1
          }
        }
        try await PreferenceSync.sync()
        if originals {
          fetchingAll = true
          stopDownloads = false
          defer { fetchingAll = false; downloadStatus = "" }
          for roll in rolls where !roll.gone && roll.id != "selftest" {
            guard !stopDownloads, !offlineMode, destination == server else { return }
            if let task = downloadRollRawsIfNeeded(roll), !(await task.value) { return }
          }
        }
        lastSync = Date()
        if verbose {
          say(updatedCount > 0 ? "Synced \(remoteList.count) rolls" : "Up to date (\(remoteList.count) rolls)")
        }
      } catch {
        syncIssue = "Sync failed. " + error.localizedDescription
        if verbose { say(syncIssue!) }
      }
    }
  }

  /// Merges remote metadata for a roll into local state (strictly per-photo newer `updatedAt` wins).
  @discardableResult func applyMergedRoll(_ r: Roll, remote: J) -> Bool {
    guard !r.gone else { return false }
    var changedAny = false
    let remoteName = remote["name"].string ?? r.name
    let remoteNameTs = Int64(remote["nameUpdatedAt"].number ?? remote["updatedAt"].number ?? 0)
    if !remoteName.isEmpty, remoteNameTs > r.nameUpdatedAt {
      r.nameUpdatedAt = remoteNameTs
      r.name = remoteName
      changedAny = true
    }
    let remoteUpdated = Int64(remote["updatedAt"].number ?? 0)
    if remoteUpdated > r.updatedAt { r.updatedAt = remoteUpdated }

    guard let rPhotos = remote["photos"].object else { return changedAny }
    r.remoteCount = rPhotos.keys.count
    var needsReload: [(Photo, String, Int)] = []

    let loaded = Dictionary(r.photos.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    for name in rPhotos.keys where !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") {
      guard let v = rPhotos[name] else { continue }
      let rTs = Int64(v["updatedAt"].number ?? 0)
      let localSaved = r.saved[name]
      let localTs = localSaved?.updatedAt ?? 0
      guard localSaved == nil || rTs > localTs else { continue }
      if let photo = loaded[name], hasPendingEdit(photo) { continue }
      let rRot = v["rot"].int ?? 0
      let rSnap = v["snap"].string
      let rFraming = Framing(angle: v["angle"].number ?? 0, stretch: v["stretch"].number ?? 0)
      let rVersions = v["versions"].string.flatMap { try? JSONDecoder().decode([EditVersion].self, from: Data($0.utf8)) } ?? []
      let rFilmLab = v["filmLab"].string.flatMap { try? JSONDecoder().decode(FilmLab.Recipe.self, from: Data($0.utf8)) }

      r.saved[name] = (rRot, rSnap, rFraming, rVersions, rFilmLab, rTs)
      changedAny = true
      if let p = loaded[name] {
        let oldRotation = p.rot
        p.rot = rRot
        p.framing = rFraming
        p.versions = rVersions
        p.filmLab = rFilmLab
        if let snap = rSnap, snap != p.snap || p.rot != oldRotation {
          p.snap = snap
          p.done = Model.converted(snap)
          if p.eid != nil { needsReload.append((p, snap, rRot)) }
        } else {
          redraw(p)
        }
      }
    }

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

  /// Downloads any missing RAW files for a synced roll on demand when the user opens it (max 2 concurrent streams).
  @discardableResult func downloadRollRawsIfNeeded(_ r: Roll) -> Task<Bool, Never>? {
    guard !Model.testing, !offlineMode, !server.isEmpty, !r.gone, r.id != "selftest", !downloadingRolls.contains(r.id) else { return nil }
    let rawDir = Model.dir("d/raw/" + r.id), destination = server
    let missing = r.saved.keys.sorted().filter { !FileManager.default.fileExists(atPath: rawDir + "/" + $0) }
    guard !missing.isEmpty else { return nil }
    downloadingRolls.insert(r.id)
    r.coming += missing.count
    Keeper.shared.work("sync-\(r.id)", true)
    return Task { @MainActor in
      var idx = 0, completed = 0, failed = 0
      defer {
        r.coming = max(0, r.coming - (missing.count - completed))
        downloadingRolls.remove(r.id)
        Keeper.shared.work("sync-\(r.id)", false)
      }
      await withTaskGroup(of: Bool.self) { group in
        func startNext() {
          guard idx < missing.count, !r.gone, !offlineMode, destination == server,
                !(fetchingAll && stopDownloads), failed < 2 else { return }
          let name = missing[idx]; idx += 1
          let dest = URL(fileURLWithPath: rawDir + "/" + name)
          let rollId = r.id
          group.addTask {
            (try? await SyncClient.downloadRaw(rollId: rollId, name: name, to: dest)) ?? false
          }
        }
        if fetchingAll { downloadStatus = "\(r.name) · 0/\(missing.count)" }
        for _ in 0..<min(2, missing.count) { startNext() }
        for await ok in group {
          completed += 1
          r.coming = max(0, r.coming - 1)
          if !ok { failed += 1 }
          if fetchingAll { downloadStatus = "\(r.name) · \(completed - failed)/\(missing.count)" }
          if !r.gone && (completed == 1 || completed % 4 == 0) {
            scan(r)
            if r.opened { loadLocalPhotos(r) }
          }
          startNext()
        }
      }
      guard !r.gone else { return false }
      scan(r)
      if r.opened { loadLocalPhotos(r) }
      if failed > 0 {
        syncIssue = "Some originals could not download. Reopen the roll to retry."
        say(syncIssue!)
      }
      return failed == 0 && completed == missing.count
    }
  }
}
