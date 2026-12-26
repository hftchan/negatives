// Native HTTPS transport (URLSession for Tailscale Funnel public links without needing Tailscale VPN)
// + seamless two-way cross-device Roll & Edit Sync between iPhone, iPad, and the Mini PC central server.
import Foundation

/// C-callable synchronous URLSession bridge registered into net.c for `https://` servers (including secret path prefixes).
private let syncSession: URLSession = {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = 20
  cfg.timeoutIntervalForResource = 180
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
  _ = sem.wait(timeout: .now() + 25)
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
  _ = sem.wait(timeout: .now() + 180)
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
    let base = String(cString: nr_net_server())
    guard !base.isEmpty, nr_net_is_offline() == 0,
          let url = URL(string: "\(base)/sync/raw?roll=\(enc(rollId))&name=\(enc(name))") else { return false }
    let (tmp, response) = try await syncSession.download(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
    let fm = FileManager.default
    let part = URL(fileURLWithPath: destURL.path + ".part")
    try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? fm.removeItem(at: part)
    try fm.moveItem(at: tmp, to: part)
    try? fm.removeItem(at: destURL)
    try fm.moveItem(at: part, to: destURL)
    return true
  }
}

// MARK: - Model Seamless Two-Way Sync
extension Model {
  /// Builds the JSON payload for one local roll matching `serve.mjs` `/sync/roll`.
  @MainActor func rollSyncPayload(_ r: Roll) -> Obj {
    var photosObj = Obj()
    let rawDir = Model.dir("d/raw/" + r.id)
    let allNames = Set(r.saved.keys).union(r.photos.map(\.name))
    for k in allNames.sorted() {
      let saved = r.saved[k]
      let live = r.photos.first { $0.name == k }
      let rot = live?.rot ?? saved?.rot ?? 0
      let snap = live?.snap ?? saved?.snap
      let framing = live?.framing ?? saved?.framing ?? Framing()
      let versions = live?.versions ?? saved?.versions ?? []
      let filmLab = live?.filmLab ?? saved?.filmLab
      let ts = saved?.updatedAt ?? r.updatedAt
      var entry: Obj = [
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
      if let sz = ((try? FileManager.default.attributesOfItem(atPath: rawDir + "/" + k))?[.size] as? NSNumber)?.int64Value {
        entry["size"] = .num(Double(sz))
      }
      photosObj[k] = .obj(entry)
    }
    return [
      "id": .str(r.id),
      "name": .str(r.name),
      "updatedAt": .num(Double(max(r.updatedAt, 1))),
      "nameUpdatedAt": .num(Double(max(r.updatedAt, 1))),
      "photos": .obj(photosObj),
    ]
  }

  /// Quietly pushes one roll's edits (and any local RAWs not yet on the server) to the Mini PC.
  @MainActor func pushRollToServer(_ r: Roll) {
    guard !Model.testing, !offlineMode, !server.isEmpty, !r.gone, r.id != "selftest" else { return }
    let rollId = r.id
    let payload = Data(J.obj(rollSyncPayload(r)).text.utf8)
    let rawDir = Model.dir("d/raw/" + rollId)
    let localFiles = ((try? FileManager.default.contentsOfDirectory(atPath: rawDir)) ?? []).filter { !$0.hasPrefix(".") }
    Task.detached(priority: .utility) {
      do {
        let (code, data) = try await SyncClient.request(method: "POST", path: "/sync/roll?id=" + enc(rollId), body: payload)
        guard code == 200, let merged = try? J(parse: data) else { return }
        await MainActor.run {
          self.online = true
          if let roll = self.rolls.first(where: { $0.id == rollId }) {
            self.applyMergedRoll(roll, remote: merged)
          }
        }
        // Upload any local RAWs that the server does not yet have
        let remotePhotos = merged["photos"].object
        for name in localFiles {
          let hasRaw = remotePhotos?[name]?["hasRaw"].bool == true
          if hasRaw { continue }
          let fileURL = URL(fileURLWithPath: rawDir + "/" + name)
          _ = try? await SyncClient.uploadRaw(rollId: rollId, name: name, fileURL: fileURL)
        }
      } catch {}
    }
  }

  /// Full two-way metadata sync across all rolls: pulls new server rolls (metadata only until opened!) + newer edits from your other device, and pushes local rolls.
  @MainActor func syncNow(verbose: Bool = false) {
    guard !Model.testing, !offlineMode, !server.isEmpty, !syncingRolls else { return }
    syncingRolls = true
    Task { @MainActor in
      defer { syncingRolls = false }
      do {
        let (code, data) = try await SyncClient.request(method: "GET", path: "/sync/rolls")
        guard code == 200, let json = try? J(parse: data), let remoteList = json["rolls"].array else {
          if verbose { say("Sync server could not be reached") }
          return
        }
        online = true
        var remoteById: [String: J] = [:]
        var updatedCount = 0
        for item in remoteList {
          guard let id = item["id"].string, !id.isEmpty, id != "selftest" else { continue }
          if item["deletedAt"].number != nil { continue }
          remoteById[id] = item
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
          let localDir = Model.dir("d/raw/" + r.id)
          let hasLocalRaws = ((try? FileManager.default.contentsOfDirectory(atPath: localDir)) ?? []).contains { !$0.hasPrefix(".") }
          if remoteById[r.id] == nil || hasLocalRaws {
            pushRollToServer(r)
          }
        }
        lastSync = Date()
        if verbose {
          say(updatedCount > 0 ? "Synced \(remoteList.count) rolls" : "Up to date (\(remoteList.count) rolls)")
        }
      } catch {
        if verbose { say("Sync failed: " + error.localizedDescription) }
      }
    }
  }

  /// Merges remote metadata for a roll into local state (strictly per-photo newer `updatedAt` wins).
  @discardableResult @MainActor func applyMergedRoll(_ r: Roll, remote: J) -> Bool {
    guard !r.gone else { return false }
    var changedAny = false
    let remoteName = remote["name"].string ?? r.name
    let remoteNameTs = Int64(remote["nameUpdatedAt"].number ?? remote["updatedAt"].number ?? 0)
    if !remoteName.isEmpty, remoteName != r.name, remoteNameTs > r.updatedAt {
      r.name = remoteName
      changedAny = true
    }
    let remoteUpdated = Int64(remote["updatedAt"].number ?? 0)
    if remoteUpdated > r.updatedAt { r.updatedAt = remoteUpdated }

    guard let rPhotos = remote["photos"].object else { return changedAny }
    r.remoteCount = rPhotos.keys.count
    var needsReload: [(Photo, String, Int)] = []

    for name in rPhotos.keys {
      guard let v = rPhotos[name] else { continue }
      let rTs = Int64(v["updatedAt"].number ?? 0)
      let localSaved = r.saved[name]
      let localTs = localSaved?.updatedAt ?? 0
      let rRot = v["rot"].int ?? 0
      let rSnap = v["snap"].string
      let rFraming = Framing(angle: v["angle"].number ?? 0, stretch: v["stretch"].number ?? 0)
      let rVersions = v["versions"].string.flatMap { try? JSONDecoder().decode([EditVersion].self, from: Data($0.utf8)) } ?? []
      let rFilmLab = v["filmLab"].string.flatMap { try? JSONDecoder().decode(FilmLab.Recipe.self, from: Data($0.utf8)) }

      if localSaved == nil || rTs > localTs {
        r.saved[name] = (rRot, rSnap, rFraming, rVersions, rFilmLab, rTs)
        changedAny = true
        if let p = r.photos.first(where: { $0.name == name }) {
          // Don't interrupt the user if they are actively dragging sliders on this exact photo
          if !(editingFilm && current === p) {
            p.rot = rRot
            p.framing = rFraming
            p.versions = rVersions
            p.filmLab = rFilmLab
            if let snap = rSnap, snap != p.snap {
              p.snap = snap
              p.done = Model.converted(snap)
              if p.eid != nil { needsReload.append((p, snap, rRot)) }
            } else {
              redraw(p)
            }
          }
        }
      }
    }

    if changedAny { writeLocalMetadata(r) }

    if !needsReload.isEmpty {
      Task { @MainActor in
        for (p, snap, rot) in needsReload {
          guard let id = p.eid, !(self.editingFilm && self.current === p) else { continue }
          try? await self.engine.restoreEdit(id, snap, rotation: rot)
          self.redraw(p)
          if self.current === p { NotificationCenter.default.post(name: .redraw, object: p) }
        }
      }
    }
    return changedAny
  }

  /// Downloads any missing RAW files for a synced roll on demand when the user opens it (max 2 concurrent streams).
  @MainActor func downloadRollRawsIfNeeded(_ r: Roll) {
    guard !Model.testing, !offlineMode, !server.isEmpty, !r.gone, r.id != "selftest", !downloadingRolls.contains(r.id) else { return }
    let rawDir = Model.dir("d/raw/" + r.id)
    let missing = r.saved.keys.sorted().filter { name in
      !FileManager.default.fileExists(atPath: rawDir + "/" + name)
    }
    guard !missing.isEmpty else { return }
    downloadingRolls.insert(r.id)
    r.coming += missing.count
    Keeper.shared.work("sync-\(r.id)", true)
    Task { @MainActor in
      defer {
        downloadingRolls.remove(r.id)
        Keeper.shared.work("sync-\(r.id)", false)
      }
      var idx = 0
      await withTaskGroup(of: Bool.self) { group in
        func startNext() {
          guard idx < missing.count, !r.gone else { return }
          let name = missing[idx]; idx += 1
          let dest = URL(fileURLWithPath: rawDir + "/" + name)
          let rollId = r.id
          group.addTask {
            (try? await SyncClient.downloadRaw(rollId: rollId, name: name, to: dest)) ?? false
          }
        }
        for _ in 0..<min(2, missing.count) { startNext() }
        for await ok in group {
          r.coming = max(0, r.coming - 1)
          if ok && !r.gone { arrived(r, last: false) }
          startNext()
        }
      }
      if !r.gone { arrived(r, last: true) }
    }
  }
}
