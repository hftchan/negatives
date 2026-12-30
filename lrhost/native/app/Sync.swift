// Native HTTPS transport (URLSession for Tailscale Funnel public links without needing Tailscale VPN)
// + true iOS background URLSession downloads + seamless two-way cross-device Roll & Edit Sync.
import Foundation
import UIKit

/// C-callable synchronous URLSession bridge registered into net.c for `https://` servers (including secret path prefixes).
private let syncSession: URLSession = {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = 30
  cfg.timeoutIntervalForResource = 3600
  cfg.waitsForConnectivity = false
  return URLSession(configuration: cfg)
}()

/// Foreground fallback transfer session that waits gracefully across Wi-Fi / cellular handoffs.
private let transferSession: URLSession = {
  let cfg = URLSessionConfiguration.default
  cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
  cfg.urlCache = nil
  cfg.timeoutIntervalForRequest = 90
  cfg.timeoutIntervalForResource = 3600
  cfg.waitsForConnectivity = true
  cfg.httpMaximumConnectionsPerHost = 3
  return URLSession(configuration: cfg)
}()

/// The live link to the mini PC. It stays open, so it has its own connection and never takes one from the downloads.
private let liveSession: URLSession = {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = 60 // the mini PC says something every 20 seconds
  cfg.timeoutIntervalForResource = 7 * 86400
  cfg.waitsForConnectivity = true
  return URLSession(configuration: cfg)
}()

/// Real iOS background URLSession delegate so large RAW transfers continue inside `nsurlsessiond`
/// when the user leaves the roll screen, switches apps, or locks the device.
/// Automatically detects environments where `com.apple.nsurlsessiond` XPC is unavailable (e.g. LiveContainer / simulator)
/// and falls back cleanly to `transferSession` + `Keeper` + persisted queue.
final class BackgroundTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  static let shared = BackgroundTransfer()
  static let sessionId = (Bundle.main.bundleIdentifier ?? "local.lrhost.negatives") + ".rawsync"
  struct DaemonUnavailable: Error {}

  private struct State {
    var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
    var dests: [Int: URL] = [:]
    var results: [Int: Result<Void, Error>] = [:]
    var byKey: [String: URLSessionDownloadTask] = [:]
    var keyForId: [Int: String] = [:]
    /// what came in before a transfer was cut off, and whether it could use mobile data
    var rest: [String: (data: Data, wifiOnly: Bool)] = [:]
    var continued = Set<Int>()
    var systemHandler: (() -> Void)?
    var daemonVerified = false
    var daemonFailed = false
  }

  private let lock = Locked(State())
  private lazy var session: URLSession = {
    let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionId)
    cfg.isDiscretionary = false
    cfg.sessionSendsLaunchEvents = true
    cfg.waitsForConnectivity = true
    cfg.allowsCellularAccess = true
    cfg.timeoutIntervalForRequest = 120
    cfg.timeoutIntervalForResource = 7200
    cfg.httpMaximumConnectionsPerHost = 3
    return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
  }()

  private static func isDaemonError(_ error: Error) -> Bool {
    let e = error as NSError
    if e.domain == NSCocoaErrorDomain && (e.code == 4097 || e.code == 4099) { return true }
    if e.domain == NSURLErrorDomain && (
      e.code == NSURLErrorUnknown ||
      e.code == NSURLErrorBackgroundSessionWasDisconnected ||
      e.code == NSURLErrorBackgroundSessionInUseByAnotherProcess ||
      e.code == NSURLErrorBackgroundSessionRequiresSharedContainer
    ) { return true }
    return false
  }

  func ensureReady() {
    guard !lock.use({ $0.daemonFailed }) else { return }
    _ = session
  }

  func handleSystemEvents(identifier: String, completionHandler: @escaping () -> Void) {
    guard identifier == Self.sessionId else { completionHandler(); return }
    ensureReady()
    lock.use { $0.systemHandler = completionHandler }
  }

  func cancel(rollId: String) {
    let prefix = rollId + "\t"
    let tasks: [URLSessionDownloadTask] = lock.use { st in
      let matched = st.byKey.filter { $0.key.hasPrefix(prefix) }
      for (k, _) in matched { st.byKey.removeValue(forKey: k) }
      return Array(matched.values)
    }
    // didCompleteWithError keeps what came in, so Resume goes on from there
    for t in tasks { t.cancel(byProducingResumeData: { _ in }) }
  }

  func download(url: URL, rollId: String, name: String, to destURL: URL) async throws {
    if lock.use({ $0.daemonFailed }) { throw DaemonUnavailable() }
    let key = "\(rollId)\t\(name)"
    let fm = FileManager.default
    try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
    req.allowsCellularAccess = !PhotoNetwork.restricted
    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let wifiOnly = PhotoNetwork.restricted
      let rest = lock.use { $0.rest.removeValue(forKey: key) }.flatMap { $0.wifiOnly == wifiOnly ? $0.data : nil }
      let task = rest.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: req)
      task.taskDescription = key
      let id = task.taskIdentifier
      let (dup, needsProbe) = lock.use { st -> (URLSessionDownloadTask?, Bool) in
        let old = st.byKey[key]
        st.byKey[key] = task
        st.keyForId[id] = key
        st.dests[id] = destURL
        st.waiters[id] = cont
        if rest != nil { st.continued.insert(id) }
        return (old, !st.daemonVerified)
      }
      dup?.cancel()
      task.resume()
      // On the first transfer, if nsurlsessiond XPC never delivers a byte within 8s, switch to foreground transferSession immediately.
      if needsProbe {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) { [weak self] in
          guard let self else { return }
          let timedOut = self.lock.use { st -> CheckedContinuation<Void, Error>? in
            guard !st.daemonVerified, let waiter = st.waiters.removeValue(forKey: id) else { return nil }
            st.daemonFailed = true
            st.dests.removeValue(forKey: id)
            st.results.removeValue(forKey: id)
            if let k = st.keyForId.removeValue(forKey: id), st.byKey[k]?.taskIdentifier == id { st.byKey.removeValue(forKey: k) }
            return waiter
          }
          if let timedOut {
            task.cancel()
            timedOut.resume(throwing: DaemonUnavailable())
          }
        }
      }
    }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    if totalBytesWritten > 0 { lock.use { $0.daemonVerified = true } }
    guard totalBytesExpectedToWrite > 0, let key = downloadTask.taskDescription else { return }
    let parts = key.components(separatedBy: "\t")
    guard parts.count == 2 else { return }
    let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
    Task { @MainActor in
      guard let r = Model.shared.rolls.first(where: { $0.id == parts[0] }), r.waiting.contains(parts[1]),
            fraction >= (r.fractions[parts[1]] ?? 0) + 0.01 else { return }
      r.fractions[parts[1]] = min(1, fraction)
    }
  }

  func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
    let waiters = lock.use { st -> [CheckedContinuation<Void, Error>] in
      st.daemonFailed = true
      let all = Array(st.waiters.values)
      st.waiters.removeAll(); st.dests.removeAll(); st.results.removeAll(); st.byKey.removeAll(); st.keyForId.removeAll()
      return all
    }
    for w in waiters { w.resume(throwing: DaemonUnavailable()) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    lock.use { $0.daemonVerified = true }
    let id = downloadTask.taskIdentifier
    let desc = downloadTask.taskDescription ?? ""
    let parts = desc.split(separator: "\t", maxSplits: 1).map(String.init)
    let fallbackDest: URL? = parts.count == 2 ? URL(fileURLWithPath: Model.dir("d/raw/\(parts[0])/\(parts[1])")) : nil
    let dest = lock.use { $0.dests[id] } ?? fallbackDest

    let outcome: Result<Void, Error> = Result {
      guard let dest else { throw Fail("Missing download destination.") }
      guard let http = downloadTask.response as? HTTPURLResponse else { throw Fail("The mini PC did not respond.") }
      let continued = lock.use { $0.continued.contains(id) }
      if let e = SyncClient.problem(http, continued: continued) { throw e }
      let fm = FileManager.default
      let folder = dest.deletingLastPathComponent()
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let part = folder.appendingPathComponent("." + UUID().uuidString)
      defer { try? fm.removeItem(at: part) }
      try fm.moveItem(at: location, to: part)
      let size = try part.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size > 0 else { throw Fail("The download was empty.") }
      guard SyncClient.whole(http, size) else { throw Fail("The download was cut short.") }
      try? fm.removeItem(at: dest)
      try fm.moveItem(at: part, to: dest)
    }

    let hadWaiter = lock.use { st -> Bool in
      st.results[id] = outcome
      return st.waiters[id] != nil
    }
    // If the app was woken up by iOS after termination, notify Model directly
    if !hadWaiter, case .success = outcome, parts.count == 2 {
      let rollId = parts[0], name = parts[1]
      Task { @MainActor in Model.shared.backgroundDownloadCompleted(rollId: rollId, name: name) }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let id = task.taskIdentifier
    let daemonErr = error.map(Self.isDaemonError) ?? false
    let (cont, stored) = lock.use { st -> (CheckedContinuation<Void, Error>?, Result<Void, Error>?) in
      if daemonErr { st.daemonFailed = true }
      st.continued.remove(id)
      if let key = task.taskDescription {
        if let part = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { st.rest[key] = (part, task.originalRequest?.allowsCellularAccess == false) }
        else if error == nil { st.rest[key] = nil }
      }
      if let key = st.keyForId.removeValue(forKey: id), st.byKey[key]?.taskIdentifier == id {
        st.byKey.removeValue(forKey: key)
      }
      st.dests.removeValue(forKey: id)
      return (st.waiters.removeValue(forKey: id), st.results.removeValue(forKey: id))
    }
    guard let cont else { return }
    if daemonErr {
      cont.resume(throwing: DaemonUnavailable())
    } else if let error {
      cont.resume(throwing: error)
    } else if let stored {
      cont.resume(with: stored)
    } else {
      cont.resume(throwing: Fail("The download did not produce a file."))
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let handler = lock.use { st -> (() -> Void)? in
      let h = st.systemHandler
      st.systemHandler = nil
      return h
    }
    if let handler {
      DispatchQueue.main.async { handler() }
    }
  }
}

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
  static let clientId = UUID().uuidString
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
    if path.hasPrefix("/sync/previews?") { req.allowsCellularAccess = !PhotoNetwork.restricted }
    req.httpMethod = method
    req.httpBody = body
    req.setValue(clientId, forHTTPHeaderField: "X-Client-Id")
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
    if code == 507 { throw DiskFull() }
    // 409: another device has already sent this photo
    guard code == 200 || code == 409 else { throw Fail(code == 0 ? unreachable : "\(name) could not be sent (\(code)).") }
  }

  /// rot: how the photo was turned when this was drawn
  static func uploadThumb(rollId: String, name: String, jpeg: Data, rot: Int) async throws {
    let path = "/sync/thumb?roll=\(enc(rollId))&name=\(enc(name))&rot=\(rot & 3)"
    let (url, plain) = try address(path)
    if plain {
      _ = try await blocking {
        let reply = jpeg.withUnsafeBytes {
          nr_net_ask("POST", path, $0.bindMemory(to: CChar.self).baseAddress, $0.count, 8000)
        }
        defer { free(reply.p) }
        return Int(reply.code)
      }
      return
    }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    req.httpMethod = "POST"
    req.httpBody = jpeg
    req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    _ = try? await syncSession.data(for: req)
  }

  /// The photo may only travel over Wi-Fi and there is none. Not a failure: it goes back in the queue.
  struct NeedsWiFi: Error {}
  /// Tells a running socket transfer to end.
  private final class Halt: @unchecked Sendable {
    let flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    init() { flag.pointee = 0 }
    deinit { flag.deallocate() }
  }

  /// nil: fine. Refused: asking again is no use. Everything else gets another try: a busy or restarting mini PC, or the fast route that went away.
  static func problem(_ r: HTTPURLResponse, continued: Bool) -> Error? {
    let code = r.statusCode
    if code == 200 || (code == 206 && continued) { return nil }
    if continued || code >= 500 || code == 408 || code == 429 || r.url?.path.hasPrefix("/fast/") == true { return Fail("The mini PC answered with error \(code).") }
    return Refused(text: code == 404 ? "The mini PC does not have this photo, or its address is not right." : "The mini PC answered with error \(code).")
  }
  /// Is the file as long as the mini PC said? For the second part of a photo that is the number after the slash.
  static func whole(_ r: HTTPURLResponse, _ size: Int) -> Bool {
    if r.statusCode == 206 { return r.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }.map { $0 == size } ?? true }
    return r.expectedContentLength < 0 || Int64(size) == r.expectedContentLength
  }

  static func downloadRaw(rollId: String, name: String, to destURL: URL) async throws {
    let path = "/sync/raw?roll=\(enc(rollId))&name=\(enc(name))"
    let (url, plain) = try address(path)
    let progress: @Sendable (Int64) -> Void = { bytes in
      Task { @MainActor in
        guard let r = Model.shared.rolls.first(where: { $0.id == rollId }), r.waiting.contains(name),
              let size = r.sizes[name], size > 0 else { return }
        r.fractions[name] = min(1, Double(bytes) / Double(size))
      }
    }
    if plain {
      try await download(path: path, to: destURL, stopped: {
        await MainActor.run { Model.shared.rolls.first { $0.id == rollId }.map { $0.gone || $0.paused } ?? true }
      }, progress: progress)
      return
    }
    // Use real iOS background URLSession so transfers continue when switching views/apps or locking screen.
    var problem: Error = Fail(unreachable)
    for attempt in 0..<3 {
      if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000) }
      do {
        try await BackgroundTransfer.shared.download(url: url, rollId: rollId, name: name, to: destURL)
        return
      } catch is BackgroundTransfer.DaemonUnavailable {
        // LiveContainer or simulator without nsurlsessiond XPC: fall back cleanly to transferSession + Keeper.
        return try await download(path: path, to: destURL, progress: progress)
      } catch let e as Refused {
        throw e
      } catch let e as NSError where e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled {
        throw e
      } catch {
        problem = error
      }
    }
    throw problem
  }

  /// Fetches a file; tries three times, and only a complete file gets its final name.
  static func download(path: String, to destURL: URL, sample: Bool = false, stopped: (@Sendable () async -> Bool)? = nil, progress: (@Sendable (Int64) -> Void)? = nil) async throws {
    var problem: Error = Fail(unreachable), rest: Data?
    for attempt in 0..<3 {
      if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000) }
      do { return try await downloadOnce(path: path, to: destURL, sample: sample, rest: rest, stopped: stopped, progress: progress) }
      catch let e as Refused { throw Fail(e.text) }
      catch let e where e is NeedsWiFi || e is CancellationError { throw e }
      catch { problem = error; rest = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data }
    }
    throw problem
  }
  struct DiskFull: Error {
    static let text = "The mini PC's disk is full, so new photos are not being sent. They are safe here. Free some space on it, then tap Sync."
  }
  struct Refused: Error, LocalizedError { let text: String; var errorDescription: String? { text } }

  private static func downloadOnce(path: String, to destURL: URL, sample: Bool, rest: Data?, stopped: (@Sendable () async -> Bool)?, progress: (@Sendable (Int64) -> Void)?) async throws {
    let (url, plain) = try address(path)
    let fm = FileManager.default, folder = destURL.deletingLastPathComponent()
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let part = folder.appendingPathComponent("." + UUID().uuidString)
    defer { try? fm.removeItem(at: part); try? fm.removeItem(atPath: part.path + ".part") }
    if plain {
      if path.hasPrefix("/sync/raw?") && !PhotoNetwork.shared.allowed { throw NeedsWiFi() }
      let halt = Halt(), photo = path.hasPrefix("/sync/raw?")
      let watch = Task.detached {
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 300_000_000)
          var st = stat()
          if let progress, stat(part.path + ".part", &st) == 0 { progress(Int64(st.st_size)) }
          // the system does not hold a plain socket to Wi-Fi, so leaving Wi-Fi ends it here
          if photo && !PhotoNetwork.shared.allowed { halt.flag.pointee = 1; return }
          if let stopped, await stopped() { halt.flag.pointee = 2; return }
        }
      }
      defer { watch.cancel() }
      guard try await blocking({ withExtendedLifetime(halt) { nr_net_file_until(path, part.path, halt.flag) } }) == 1 else {
        switch halt.flag.pointee {
        case 1: throw NeedsWiFi()
        case 2: throw CancellationError()
        default: throw Fail(unreachable)
        }
      }
    } else {
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
      if path.hasPrefix("/sync/raw?") { request.allowsCellularAccess = !PhotoNetwork.restricted }
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      let _: Int = try await withCheckedThrowingContinuation { next in
        let watch = Locked(nil as NSKeyValueObservation?)
        let done: @Sendable (URL?, URLResponse?, Error?) -> Void = { tmp, response, error in
          watch.use { $0?.invalidate(); $0 = nil }
          next.resume(with: Result { () -> Int in
            if let error { throw error }
            guard let tmp, let http = response as? HTTPURLResponse else { throw Fail(unreachable) }
            if let e = SyncClient.problem(http, continued: rest != nil) { throw e }
            try fm.moveItem(at: tmp, to: part)
            let size = try part.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard whole(http, size) else { throw Fail("The download was cut short.") }
            return 200
          })
        }
        let task = rest.map { transferSession.downloadTask(withResumeData: $0, completionHandler: done) } ?? transferSession.downloadTask(with: request, completionHandler: done)
        if let progress {
          let seen = task.observe(\.countOfBytesReceived) { t, _ in progress(t.countOfBytesReceived) }
          watch.use { $0 = seen }
        }
        task.resume()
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
  func rollSyncPayload(_ r: Roll, only: [String]? = nil) -> Obj {
    var photos = Obj()
    for name in only ?? Set(r.saved.keys).union(r.photos.map(\.name)).sorted() {
      let v = r.saved[name]
      var entry: Obj = [
        "versions": .null, "filmLab": .null,
        "rot": J(v?.rot ?? 0),
        "turned": .bool(r.turned.contains(name)),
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
    for (name, t) in r.removed where only == nil { photos[name] = .obj(["deletedAt": .num(Double(t)), "updatedAt": .num(Double(t))]) }
    return [
      "id": .str(r.id),
      "name": .str(r.name),
      "updatedAt": .num(Double(max(r.updatedAt, 1))),
      "nameUpdatedAt": .num(Double(r.nameUpdatedAt)),
      "films": .obj(r.filmObj),
      "filmsUpdatedAt": .num(Double(r.filmNamesAt)),
      "photos": .obj(photos),
    ]
  }

  /// Quietly sends one roll's edits, and any originals the mini PC does not have yet.
  /// Just these photos, for edits that are still going on: small and quick, also on a long roll. What fails goes with the next full push.
  @MainActor func pushPhotos(_ r: Roll, _ names: [String]) async {
    guard canSync, !r.gone, syncable(r.id), !names.isEmpty else { return }
    let destination = server, body = Data(J.obj(rollSyncPayload(r, only: names)).text.utf8)
    guard let (code, data) = try? await SyncClient.request(method: "POST", path: "/sync/roll?id=" + enc(r.id) + "&part=1", body: body, timeout: 15),
          code == 200, server == destination, !r.gone, let merged = try? J(parse: data), merged["id"].string == r.id else { return }
    // a mini PC from before 3.6 answers with the whole roll, which is fine too
    applyMergedRoll(r, remote: merged)
  }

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
            if serverFull { return false } // edits still go out; photos are tried again at the next sync
            guard r.photos.contains(photo) else { continue }
            try await SyncClient.uploadRaw(rollId: r.id, name: photo.name, fileURL: URL(fileURLWithPath: photo.src.file))
            r.cloud.insert(photo.name)
          }
        } catch is SyncClient.DiskFull {
          serverFull = true
          syncIssue = SyncClient.DiskFull.text
          if !r.uploadAgain { return false }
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
    serverFull = false
    defer { syncingRolls = false }
    func problem(_ text: String) -> Bool {
      syncIssue = text
      if verbose { say(text) }
      return false
    }
    // the permanent address may work when this one does not
    func unreached(_ e: Error?, _ code: Int) async -> Bool {
      online = false
      let here = server
      if await tryHome() { Task { @MainActor in self.syncNow(verbose: verbose, originals: originals) }; return false }
      guard server == here, canSync else { return false }
      lost = Self.explain(e, code: code, server: here)
      return problem(lost ?? "")
    }
    do {
      await flush()
      let destination = server
      func stopped() -> Bool { server != destination || !canSync }
      let code: Int, data: Data
      do { (code, data) = try await SyncClient.request(path: "/sync/rolls") } catch { return stopped() ? false : await unreached(error, 0) }
      if stopped() { return false }
      guard code == 200, let list = (try? J(parse: data))?["rolls"].array else { return await unreached(nil, code) }
      online = true
      lost = nil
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
      if unsent > 0 { return problem(serverFull ? SyncClient.DiskFull.text : "Some photos were not sent yet. They are safe here; tap Sync to try again.") }
      lastSync = Date()
      await learnHome()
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

    var cloud = Set<String>(), needsReload: [(Photo, String, Int)] = [], learned = r.takeFilmNames(remote)
    let loaded = Dictionary(r.photos.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    for name in photos.keys where !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") {
      guard let v = photos[name] else { continue }
      if v["hasRaw"].bool == true { cloud.insert(name) }
      if let n = v["size"].number { r.sizes[name] = Int64(n) }
      if r.seen[name, default: Seen()].take(Seen(v)) { learned = true; if let p = loaded[name], !p.own { redraw(p) } }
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
      // apps from before 3.7 do not say whether you turned it: then any turn counts
      if v["turned"].bool ?? (rot != 0) { r.turned.insert(name) } else { r.turned.remove(name) }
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
          if current === p { NotificationCenter.default.post(name: .redraw, object: p) }
        }
      }
    }
    if remote["partial"].bool == true { cloud.formUnion(r.cloud) } // only some photos were asked for
    if r.cloud != cloud { r.cloud = cloud }
    tally(r)
    if learned { sortFilms(r) }
    if learned || changedAny { upright(r); writeLocalMetadata(r) }
    if !needsReload.isEmpty {
      Task { @MainActor in
        for (p, snap, _) in needsReload {
          guard let id = p.eid, p.snap == snap, !self.hasPendingEdit(p) else { continue }
          try? await self.engine.restoreEdit(id, snap, rotation: p.rot)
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
    if r.ghosts != list { if list.contains(where: { r.previews[$0] == nil }) { r.previewsTried = false }; r.ghosts = list }
    sortFilms(r)
  }
  private func previewFile(_ r: Roll) -> URL { URL(fileURLWithPath: Model.dir("d/p/" + r.id + "-v3.json")) }
  func loadPreviews(_ r: Roll) {
    let file = previewFile(r)
    Task { @MainActor in
      let found = await Task.detached { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Preview].self, from: $0) } }.value
      if let found, r.previews.isEmpty { r.take(found) }
    }
  }
  struct Preview: Codable { var jpg: Data?, tag: String?, rot: Int? }
  private struct PreviewAnswer: Decodable { let photos: [String: Preview], more: Bool }
  /// The small pictures this device does not have yet, some at a time: the automatic print, or your own edit from another device.
  @MainActor func fetchPreviews(_ r: Roll) async {
    guard canSync, !r.loadingPreviews else { return }
    r.loadingPreviews = true
    r.previewNotice = ""
    defer { r.loadingPreviews = false }
    var got = false
    for _ in 0..<60 {
      guard PhotoNetwork.shared.allowed else { r.previewNotice = "Waiting for Wi-Fi"; break }
      let body = try? JSONEncoder().encode(["have": r.previewTags])
      guard !r.gone, let (code, data) = try? await SyncClient.request(method: "POST", path: "/sync/previews?roll=" + enc(r.id) + "&invert=1", body: body ?? Data("{}".utf8), timeout: 120), code == 200 else { break }
      let answer = await Task.detached { () -> PreviewAnswer? in
        if let a = try? JSONDecoder().decode(PreviewAnswer.self, from: data) { return a }
        return (try? JSONDecoder().decode([String: Data].self, from: data)).map { PreviewAnswer(photos: $0.mapValues { Preview(jpg: $0) }, more: false) } // a mini PC from before 3.7
      }.value
      guard let answer, !r.gone else { break }
      r.previewsTried = true
      if !answer.photos.isEmpty { r.take(answer.photos); got = true }
      if !answer.more { break }
    }
    if r.previewNotice.isEmpty && r.ghosts.contains(where: { r.previews[$0] == nil }) {
      r.previewNotice = "Some previews are unavailable. Retry in the network menu."
    }
    guard got, !r.gone else { return }
    let file = previewFile(r), all = r.previews.reduce(into: [String: Preview]()) { $0[$1.key] = Preview(jpg: $1.value, tag: r.previewTags[$1.key], rot: r.previewRot[$1.key]) }
    await Task.detached(priority: .utility) {
      try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      if let d = try? JSONEncoder().encode(all) { try? d.write(to: file, options: .atomic) }
    }.value
    for e in [".json", "-v2.json"] { try? FileManager.default.removeItem(atPath: Model.dir("d/p/" + r.id + e)) }
  }
  /// another device changed a photo, or the mini PC finished its automatic prints: soon, and once for many
  func refreshPreviews(_ r: Roll) {
    r.refresh?.cancel()
    r.refresh = Task { @MainActor in try? await Task.sleep(nanoseconds: 1_500_000_000); if !Task.isCancelled, !r.gone, !r.ghosts.isEmpty { await fetchPreviews(r) } }
  }

  func missing(_ r: Roll) -> [String] { r.ghosts.filter(r.cloud.contains) }
  func missingBytes(_ r: Roll) -> Int64 { missing(r).reduce(0) { $0 + (r.sizes[$1] ?? 32_000_000) } }
  func selectedBytes(_ r: Roll, names: [String]) -> Int64 { names.reduce(0) { $0 + (r.sizes[$1] ?? 32_000_000) } }
  static func freeBytes() -> Int64 {
    let home = URL(fileURLWithPath: NSHomeDirectory())
    return (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max
  }


  // MARK: persistent download queue & foreground recovery
  private static var queueFile: URL { URL(fileURLWithPath: Model.dir("d/downloads.json")) }
  func persistDownloadQueue() {
    guard !Model.testing || syncTesting else { return }
    var entries: [[String]] = []
    for r in rolls where !r.gone && !r.paused {
      var seen = Set<String>()
      for n in r.queue where seen.insert(n).inserted { entries.append([r.id, n]) }
      for n in r.waiting.sorted() where seen.insert(n).inserted { entries.append([r.id, n]) }
    }
    if entries.isEmpty {
      try? FileManager.default.removeItem(at: Self.queueFile)
    } else if let data = try? JSONEncoder().encode(entries) {
      try? FileManager.default.createDirectory(at: Self.queueFile.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: Self.queueFile, options: .atomic)
    }
  }

  @MainActor func resumePersistedDownloads() {
    guard canSync, let data = try? Data(contentsOf: Self.queueFile),
          let entries = try? JSONDecoder().decode([[String]].self, from: data), !entries.isEmpty else { return }
    var byRoll: [String: [String]] = [:]
    for item in entries where item.count == 2 { byRoll[item[0], default: []].append(item[1]) }
    var startedAny = false
    for (id, names) in byRoll {
      guard let r = rolls.first(where: { $0.id == id && !$0.gone && !$0.paused }) else { continue }
      let local = Set(r.photos.map(\.name))
      if r.download == nil && !r.queue.isEmpty { fetchSelected(r, names: r.queue); startedAny = true; continue }
      let needed = names.filter { !local.contains($0) && !r.waiting.contains($0) && (r.cloud.contains($0) || r.saved[$0] != nil) }
      if !needed.isEmpty {
        r.cloud.formUnion(needed)
        fetchSelected(r, names: needed)
        startedAny = true
      }
    }
    if !startedAny { persistDownloadQueue() }
  }

  @MainActor func handleForeground() {
    isBackground = false
    rolls.forEach { $0.retries = 0 }
    for r in rolls where !r.gone && r.needsScan {
      r.needsScan = false
      scan(r)
      if r.opened { loadLocalPhotos(r) }
    }
    if phase == .ready, !Model.testing {
      resumePersistedDownloads()
    }
  }

  @MainActor func backgroundDownloadCompleted(rollId: String, name: String) {
    guard let r = rolls.first(where: { $0.id == rollId && !$0.gone }) else { return }
    r.waiting.remove(name)
    r.queue.removeAll { $0 == name }
    r.fractions[name] = nil
    r.downloadBatchDone += 1
    let inBg = isBackground || UIApplication.shared.applicationState == .background
    if inBg {
      r.needsScan = true
    } else {
      scan(r)
      if r.opened { loadLocalPhotos(r) }
    }
    persistDownloadQueue()
  }

  /// Fetches specific cloud photos selected from the positive contact sheet.
  @discardableResult func fetchSelected(_ r: Roll, names: [String]) -> Task<Bool, Never>? {
    guard canSync, !r.gone, syncable(r.id) else { return nil }
    let local = Set(r.photos.map(\.name))
    let retry = r.download == nil ? r.queue : []
    if r.download == nil { r.waiting = []; r.queue = [] }
    var unique = Set<String>()
    let wanted = (retry + names).filter { unique.insert($0).inserted }.filter { !local.contains($0) && r.cloud.contains($0) && !r.waiting.contains($0) }
    // paused a moment ago and still winding down: what it was fetching has to come back too
    if r.paused && r.download != nil { r.paused = false; r.heldDownloads = [] }
    guard !wanted.isEmpty else { return r.download }
    r.paused = false
    if r.download == nil { r.downloadBatchDone = 0; r.heldDownloads = [] }
    r.waiting.formUnion(wanted)
    r.downloadBatchTotal = r.downloadBatchDone + r.waiting.count
    r.queue += wanted
    persistDownloadQueue()
    if let running = r.download { return running }
    downloadingRolls.insert(r.id)
    let task = Task { @MainActor in await runDownloads(r) }
    r.download = task
    return task
  }

  /// Fetches one original at once, or all that are missing. Three at a time.
  @discardableResult func fetchOriginals(_ r: Roll, first: String? = nil) -> Task<Bool, Never>? {
    guard canSync, !r.gone, syncable(r.id) else { return nil }
    r.paused = false
    if r.download == nil { r.downloadBatchDone = 0 }
    r.heldDownloads = []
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
    r.downloadBatchTotal = r.downloadBatchDone + r.waiting.count
    persistDownloadQueue()
    if let running = r.download { return running }
    guard !r.queue.isEmpty else { return nil }
    downloadingRolls.insert(r.id)
    let task = Task { @MainActor in await runDownloads(r) }
    r.download = task
    return task
  }
  func pauseDownloads(_ r: Roll) {
    r.heldDownloads = r.waiting.sorted()
    r.paused = true
    r.waiting.subtract(r.queue)
    r.queue = []
    BackgroundTransfer.shared.cancel(rollId: r.id)
    persistDownloadQueue()
  }
  func pauseAllDownloads() { stopDownloads = true; rolls.forEach(pauseDownloads) }

  @MainActor private func runDownloads(_ r: Roll) async -> Bool {
    let destination = server, folder = Model.dir("d/raw/" + r.id)
    // failures: how many in a row. One photo that works means the connection is fine again.
    var failures = 0, trouble: String?, hiccup: String?, outOfSpace = false, again = Set<String>()
    Keeper.shared.work("sync-" + r.id, true)
    BackgroundTransfer.shared.ensureReady()
    // "repeat": photos can be asked for just as the last transfer ends
    repeat { await withTaskGroup(of: (String, Error?).self) { group in
      func next() {
        guard !r.gone, !r.paused, canSync, server == destination, failures < 3, !r.queue.isEmpty else { return }
        guard Model.freeBytes() > 1_500_000_000 else {
          outOfSpace = true
          trouble = "This device is almost full, so the download stopped."
          r.queue = []
          return
        }
        let name = r.queue.removeFirst(), id = r.id
        r.waitingWiFi = !PhotoNetwork.shared.allowed
        group.addTask {
          while !PhotoNetwork.shared.allowed {
            if await MainActor.run(body: { r.gone || r.paused || !self.canSync }) { return (name, CancellationError()) }
            try? await Task.sleep(nanoseconds: 900_000_000)
          }
          if await MainActor.run(body: { r.waitingWiFi = false; return r.gone || r.paused || !self.canSync }) { return (name, CancellationError()) }
          do { try await SyncClient.downloadRaw(rollId: id, name: name, to: URL(fileURLWithPath: folder + "/" + name)); return (name, nil) }
          catch { return (name, error) }
        }
      }
      for _ in 0..<3 { next() }
      for await (name, err) in group {
        r.fractions[name] = nil
        let cancelled = err is CancellationError || ((err as NSError?)?.domain == NSURLErrorDomain && (err as NSError?)?.code == NSURLErrorCancelled)
        let noWiFi = err is SyncClient.NeedsWiFi || (err != nil && !(err is SyncClient.Refused) && !PhotoNetwork.shared.allowed)
        if r.gone {
          r.waiting.remove(name)
          try? FileManager.default.removeItem(atPath: folder)
          continue
        }
        if let err {
          if !r.paused && canSync && (noWiFi || (cancelled && again.insert(name).inserted)) {
            // Resumed before the cut-off transfer had ended, or Wi-Fi went away: it is still wanted.
            if !r.queue.contains(name) { r.queue.insert(name, at: 0) }
          } else if r.paused || cancelled || err is SyncClient.Refused {
            r.waiting.remove(name)
            if let ref = err as? SyncClient.Refused { trouble = ref.text }
          } else {
            // Re-queue transient failures so returning to foreground can seamlessly auto-resume!
            failures += 1
            hiccup = err.localizedDescription
            if !r.queue.contains(name) { r.queue.append(name) }
          }
        } else {
          failures = 0
          hiccup = nil
          r.retries = 0
          r.waiting.remove(name)
          r.downloadBatchDone += 1
          if r.saved[name] == nil {
            try? FileManager.default.removeItem(atPath: folder + "/" + name) // deleted meanwhile
          } else {
            let inBg = isBackground || UIApplication.shared.applicationState == .background
            if inBg {
              // Never run LibRaw / Metal unpack in background — defer until foreground to prevent iOS jetsam/GPU crashes.
              r.needsScan = true
            } else {
              scan(r)
              if r.opened { loadLocalPhotos(r) }
              if r.openNext == name, path.last == .roll(r), let p = r.photos.first(where: { $0.name == name }) { r.openNext = nil; edit(p) }
            }
          }
        }
        persistDownloadQueue()
        if fetchingAll { downloadStatus = "\(r.name) · \(r.photos.count) of \(r.totalCount)" }
        next()
      }
    } } while !r.gone && !r.paused && canSync && server == destination && failures < 3 && !outOfSpace && !r.queue.isEmpty
    let moved = server != destination && !r.queue.isEmpty
    if r.paused || r.gone || outOfSpace || (hiccup == nil && !moved) {
      r.queue = []
      r.waiting = []
      r.downloadBatchTotal = 0
      r.downloadBatchDone = 0
    } else {
      // Keep remaining queue persisted on disk so foregrounding or retrying resumes cleanly.
      r.waiting = Set(r.queue)
    }
    persistDownloadQueue()
    r.download = nil
    r.fractions = [:]
    r.waitingWiFi = false
    downloadingRolls.remove(r.id)
    Keeper.shared.work("sync-" + r.id, false)
    if moved, canSync { resumePersistedDownloads(); return false }
    if hiccup != nil, !r.gone, !r.paused, !outOfSpace, !isBackground, r.retries < 6 {
      // by itself again soon: after 10 seconds, 20, 40 …
      r.retries += 1
      let wait = UInt64(5 << r.retries)
      Task { @MainActor in try? await Task.sleep(nanoseconds: wait * 1_000_000_000); if r.download == nil, !r.paused, !r.gone, !self.isBackground { self.resumePersistedDownloads() } }
      if r.retries == 1 { say("The connection was lost. The download goes on by itself.") }
      return false
    }
    if let t = trouble ?? hiccup, !r.gone, !r.paused {
      syncIssue = t
      if !isBackground { say(t) }
    }
    return trouble == nil && hiccup == nil && !r.gone
  }

  // MARK: live link
  /// The mini PC tells us at once when another device changed something.
  func startLiveSync() {
    guard canSync, !Model.testing, !isBackground, liveSyncTask == nil else { return }
    let base = server
    guard let url = URL(string: base + "/sync/events"), url.scheme == "http" || url.scheme == "https" else { return }
    liveSyncTask = Task { @MainActor [weak self] in
      var wait: UInt64 = 1, first = true, missed = 0
      while !Task.isCancelled {
        guard let self, self.canSync, self.server == base else { return }
        do {
          var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
          req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
          req.setValue(SyncClient.clientId, forHTTPHeaderField: "X-Client-Id")
          let (bytes, response) = try await liveSession.bytes(for: req)
          let code = (response as? HTTPURLResponse)?.statusCode ?? 0
          if code == 404 { return } // a mini PC from before 3.6: the usual sync still works
          guard code == 200, !Task.isCancelled else { throw Fail("no live link") }
          self.liveSyncConnected = true
          wait = 1
          missed = 0
          if !first || self.lost != nil { self.syncNow() } // what happened while the link was down
          if !first || self.lost != nil { self.rolls.forEach { $0.retries = 0 }; self.resumePersistedDownloads() }
          first = false
          for try await line in bytes.lines {
            if Task.isCancelled { return }
            if line.hasPrefix("data: "), let e = try? J(parse: Data(line.dropFirst(6).utf8)), e["sender"].string != SyncClient.clientId { await self.heard(e) }
          }
        } catch {
          // the reason can change while the link is down
          if error is URLError, !Task.isCancelled, self.lost != nil { self.lost = Self.explain(error, code: 0, server: base); self.syncIssue = self.lost }
        }
        if Task.isCancelled { return }
        self.liveSyncConnected = false
        missed += 1
        if missed == 3, self.lost == nil { self.syncNow() } // finds out what is wrong, and says so
        try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
        wait = min(wait * 2, 30)
      }
    }
  }
  func stopLiveSync() {
    liveSyncTask?.cancel()
    liveSyncTask = nil
    liveSyncConnected = false
  }
  @MainActor private func heard(_ e: J) async {
    guard let type = e["type"].string else { return }
    if type == "preferences" { _ = try? await PreferenceSync.sync(); return }
    guard let id = e["id"].string, syncable(id) else { return }
    switch type {
    case "roll": await pullRoll(id, photos: (e["photos"].array ?? []).compactMap(\.string))
    case "sensorcal": if let r = rolls.first(where: { $0.id == id }) { fetchCalibration(r) }
    default: break
    }
  }
  /// photos: only these, when the mini PC says which ones changed
  @MainActor func pullRoll(_ id: String, photos: [String] = []) async {
    let known = rolls.first { $0.id == id }
    let some = known == nil ? "" : photos.map { "&photo=" + enc($0) }.joined()
    guard canSync, let (code, data) = try? await SyncClient.request(path: "/sync/roll?id=" + enc(id) + some, timeout: 20),
          code == 200, let merged = try? J(parse: data), merged["id"].string == id else { return }
    if known == nil || merged["deletedAt"].number != nil { await syncAll(); return } // new and deleted rolls: the full sync knows what to do
    if let known { applyMergedRoll(known, remote: merged); refreshPreviews(known) }
  }

  // MARK: measurements of a roll
  /// Sensor dust and faulty pixels the mini PC measured. Raw files read from now on are corrected (nr_cal_dir), also without a connection.
  func fetchCalibration(_ r: Roll) {
    guard canSync, !Model.testing, syncable(r.id) else { return }
    Task { @MainActor in
      guard let (code, data) = try? await SyncClient.request(path: "/sync/sensorcal?id=" + enc(r.id), timeout: 15), code == 200, data.starts(with: Data("NRCAL 2 ".utf8)) else { return }
      let file = URL(fileURLWithPath: Model.dir("d/cal/" + r.id + ".cal"))
      guard (try? Data(contentsOf: file)) != data else { return }
      try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard (try? data.write(to: file, options: .atomic)) != nil else { return }
      // small pictures made before are read again the next time the roll is loaded
      for p in r.photos { for e in [".json", ".s", ".t"] { try? FileManager.default.removeItem(atPath: p.src.cache + e) } }
    }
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
