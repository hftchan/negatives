// The self-test app: goes through every feature and runs the device performance checks
// (Metal GPU roofline, CPU core scaling, GPU vs CPU demosaic/develop shootout, 120Hz frame pacing, concurrency sweep, 100% offline verification).
import ImageIO
import Photos
import SwiftUI
@MainActor @Observable final class SelfTest { static let shared = SelfTest(); struct Row: Identifiable { let id: Int, step: String, ok: Bool?, took: Double, info: Obj }
  var rows: [Row] = []; var now = ""; var done = false; var hide = false; var open = false; @ObservationIgnored private var state: Obj = [:]; @ObservationIgnored private let run = "native-" + String(Int(Date().timeIntervalSince1970)); private var m: Model { Model.shared }
  private let dir = Model.dir("d/out/test"); private var roll: Roll? { m.rolls.first { $0.id == "selftest" } }
#if targetEnvironment(simulator)
  let sim = true
#else
  let sim = false
#endif
  var total: Int { steps.count }
  private(set) var running = false
  var stopped = false
  var sent = false
  func begin() {
    guard !running, !done else { return }
    running = true
#if SANITIZED
    // One mistake on purpose: a report without it would only mean that the detector is not listening.
    for _ in 0..<2 { Thread.detachNewThread { for _ in 0..<500 { deliberateRace += 1; usleep(1000) } } }
#endif
    let fm = FileManager.default
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    // A new process has no open editor or loaded photos. Rebuild prerequisites
    // instead of skipping into a later test with an empty in-memory roll.
    if let old = try? J(parse: Data(contentsOf: URL(fileURLWithPath: dir + "/state.json"))),
       !old["done"].bool, let step = old["cur"].string {
      state["previousInterruption"] = .str(step)
    }
    try? fm.removeItem(atPath: Model.dir("d/s/selftest.json"))
    for k in ["raw", "c", "out"] { try? fm.removeItem(atPath: Model.dir("d/\(k)/selftest")) }
    state["build"] = .str(Model.version)
    m.start()
    Task { @MainActor in
      defer { running = false; UIApplication.shared.isIdleTimerDisabled = false }
      now = "Connect to the mini PC"
      await until(.infinity) { m.phase == .ready }
      UIApplication.shared.isIdleTimerDisabled = true
      for i in steps.indices {
        now = steps[i].0
        state["i"] = J(i)
        state["cur"] = .str(now)
        save()
        if i == 2 || now.hasPrefix("Lab ") { await sendProgress() }
        let t = ms()
        var ok: Bool? = false, info: Obj = [:]
        do { (ok, info) = try await steps[i].1() }
        catch { info["error"] = .str(error.localizedDescription) }
        info["MB"] = J(memory())
        info["availableMB"] = J(Int(os_proc_available_memory() >> 20))
        info["thermal"] = .str(thermalName())
        let elapsed = ms() - t
        rows.append(Row(id: i + 1, step: steps[i].0, ok: ok, took: elapsed, info: info))
        add(i, ok, elapsed, info)
        if (i == 2 || i == 3) && ok != true {
          stopped = true
          state["stopped"] = true
          break
        }
      }
      now = ""
      done = true
      state["done"] = true
      save()
      open = true
      await sendProgress()
    }
  }
  func retry() {
    guard !running else { return }
    if let r = roll { m.delete(r) }
    state = [:]; rows = []; open = false; stopped = false; done = false; sent = false
    begin()
  }
  func sendProgress() async {
    let data = Data(J.obj(state).text.utf8)
    let result = try? await SyncClient.request(method: "POST", path: "/report?run=\(run)&name=log.json", body: data, timeout: 6)
    if done { sent = result?.0 == 200 }
  }
  private func add(_ i: Int, _ ok: Bool?, _ t: Double, _ info: Obj) { var o: Obj = ["n": J(i + 1), "step": .str(steps[i].0), "ok": ok.map { .bool($0) } ?? .null, "took": J(Int(t))]; o.merge(info); state["log"] = .arr((state["log"]?.array ?? []) + [.obj(o)]); state["i"] = J(i); save() }
  private func save() { try? Data(J.obj(state).text.utf8).write(to: URL(fileURLWithPath: dir + "/state.json"), options: .atomic) }
  private func memory() -> Int { var i = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4); let r = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }; return r == KERN_SUCCESS ? Int(i.phys_footprint >> 20) : 0 }
  private func thermalName() -> String { switch ProcessInfo.processInfo.thermalState { case .nominal: return "nominal"; case .fair: return "fair"; case .serious: return "serious"; case .critical: return "critical"; @unknown default: return "unknown" } }
  // MARK: helpers
  @discardableResult private func until(_ s: Double, _ f: @MainActor () -> Bool) async -> Bool { let t = ms(); while !f() { if ms() - t > s * 1000 { return false }; try? await Task.sleep(nanoseconds: 20_000_000) }; return true }
  private func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
  /// in the simulator the script outside takes a picture of the whole screen
  private func shot(_ n: String) async { if !sim { return }; await pause(1.6); hide = true; m.toast = nil; await pause(0.5); state["shot"] = .str(n); save(); await until(90) { FileManager.default.fileExists(atPath: dir + "/" + n + ".seen") }; state["shot"] = nil; hide = false }
  private var convertButton: Node? { m.panel?.find { $0.kind == "push_button" && $0.title.uppercased().hasPrefix("CONVERT") && !$0.hidden } }
  private func need() throws -> Photo { guard let p = roll?.photos.first(where: { $0.shot != nil }) else { throw Fail("no photo is loaded") }; return p }
  private func bytes(_ i: CGImage) -> [UInt8] { var a = [UInt8](repeating: 0, count: 64 * 64 * 4); let c = CGContext(data: &a, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: Space.sRGB.cg, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!; c.interpolationQuality = .high; c.draw(i, in: CGRect(x: 0, y: 0, width: 64, height: 64)); return a }
  private func diff(_ a: [UInt8], _ b: [UInt8]) -> (Double, Int) { var s = 0, x = 0, n = 0; for i in 0..<min(a.count, b.count) where i & 3 != 3 { let d = abs(Int(a[i]) - Int(b[i])); s += d; x = max(x, d); n += 1 }; return (Double(s) / Double(max(1, n)), x) }
  private func diffRGB(_ a: Data, _ b: Data) -> (Double, Int) { var s = 0, x = 0, n = 0; let m = min(a.count, b.count); a.withUnsafeBytes { ab in b.withUnsafeBytes { bb in for i in 0..<m where (i & 3) != 3 { let d = abs(Int(ab[i]) - Int(bb[i])); s += d; if d > x { x = d }; n += 1 } } }; return (Double(s) / Double(max(1, n)), x) }
  private func fresh(_ n: Int) throws -> Roll { let r = Roll("selftest", "Harbour, August"); m.rolls.insert(r, at: 0); return r }
  private func fetch(_ n: String, _ to: String) async throws {
    let dest = URL(fileURLWithPath: to)
    let cache = URL(fileURLWithPath: Model.dir("samples/" + n))
    let fm = FileManager.default
    if !fm.fileExists(atPath: cache.path) {
      let was = now, name = n.contains("-1.") ? "sample photo 1 of 2" : "sample photo 2 of 2"
      now = "Downloading " + name
      defer { now = was }
      try await SyncClient.download(path: "/files/" + n, to: cache, sample: true) { bytes in
        Task { @MainActor in if SelfTest.shared.now.hasPrefix("Downloading") { SelfTest.shared.now = "Downloading \(name) · \(bytes / 1_000_000) MB" } }
      }
    }
    try fm.copyItem(at: cache, to: dest)
  }
  private func round1(_ v: Double) -> J { .num((v * 10).rounded() / 10) }
  private func round2(_ v: Double) -> J { .num((v * 100).rounded() / 100) }
  // MARK: the steps
  @ObservationIgnored private lazy var steps: [(String, @MainActor () async throws -> (Bool?, Obj))] = [
    ("The app starts with the plug-in", { [self] in let t = ms(); await until(90) { m.phase == .ready || m.phase == .address || { if case .failed = m.phase { return true } else { return false } }() }; return (m.phase == .ready, ["build": .str(Model.version), "phase": .str("\(m.phase)"), "ms": J(Int(ms() - t)), "ios": .str(UIDevice.current.systemVersion), "cores": J(ProcessInfo.processInfo.activeProcessorCount), "GB": round1(Double(ProcessInfo.processInfo.physicalMemory) / 1e9), "availableMB": J(Int(os_proc_available_memory() >> 20)), "gpu": .str(GPU.shared?.dev.name ?? "none"), "conservative": .bool(GPU.shared?.conservative ?? false)]) }),
    ("Nothing is imported at the start", { [self] in await pause(1); if m.rolls.isEmpty { await shot("1-empty") }; return (Pickers.shared.top?.presentedViewController == nil && m.path.isEmpty, ["rolls": J(m.rolls.count)]) }),
    ("Sample photos arrive", { [self] in
      let d = Model.dir("d/raw/selftest"), t = ms()
      try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
      for k in 1...2 { try await fetch("sample-negative-\(k).raf", d + "/DSCF0\(k)1.raf") }
      _ = try fresh(0)
      return (true, ["ms": J(Int(ms() - t))])
    }),
    ("Photos are read", { [self] in
      guard let r = roll else { throw Fail("No sample roll") }
      let t = ms()
      m.arrived(r, last: true)
      let ready = await until(90) { r.coming == 0 && r.photos.count == 2 && r.photos.allSatisfy { $0.shot != nil } || r.photos.contains { $0.failed != nil } }
      guard ready, r.photos.count == 2, r.photos.allSatisfy({ $0.shot != nil }) else {
        throw Fail(r.photos.compactMap(\.failed).first ?? "The two sample photos could not be opened.")
      }
      return (true, ["msTwo": J(Int(ms() - t)), "camera": .str(r.photos.first?.shot?.info.model ?? "")])
    }),
    ("Graphics chip and processor draw the same", { [self] in let p = try need(); guard let g = GPU.shared, let q = m.plan(p), let i = p.eid else { throw Fail("no Metal") }; let pic = try await m.engine.small(i), t = ms(), a = g.read(pic, q, pic.w, pic.h), tg = ms() - t, t2 = ms(), b = render(pic, q, [0, 0, 1, 1], size: nil, space: .sRGB, stride: 4), d = diff(a, [UInt8](b.a)); return (!a.isEmpty && d.0 < 1 && d.1 < 40, ["mean": .num((d.0 * 1000).rounded() / 1000), "max": J(d.1), "gpuMs": round1(tg), "cpuMs": round1(ms() - t2), "size": .str("\(pic.w)x\(pic.h)")]) }),
    ("The photo opens and is sharp", { [self] in let p = try need(), t = ms(); m.path = [.roll(p.roll)]; await pause(0.8); m.edit(p); await until(20) { (GPU.shared?.size(p.id) ?? 0) > 0 }; let first = ms() - t - 800; await until(30) { (GPU.shared?.size(p.id) ?? 0) >= 1900 }; let n = GPU.shared?.size(p.id) ?? 0; return (n >= 1900, ["firstMs": J(Int(first)), "sharpMs": J(Int(ms() - t - 800)), "pixels": J(n)]) }),
    ("iPad comparison and memory budget", { [self] in
      guard UIDevice.current.userInterfaceIdiom == .pad else { return (nil, ["note": "iPad only"]) }
      guard let root = Pickers.shared.top?.view, let gpu = GPU.shared else { throw Fail("Missing iPad editor or Metal device") }
      let p = try need()
      @MainActor func frames(_ view: UIView) -> [CGRect] {
        guard !view.isHidden, view.alpha > 0, view.window != nil else { return [] }
        if view is Canvas { return [view.convert(view.bounds, to: root)] }
        return view.subviews.flatMap { frames($0) }
      }
      let center = NotificationCenter.default
      center.post(name: .tool, object: "compare")
      let paired = await until(4) {
        let rects = frames(root)
        return rects.count == 2 && !rects[0].intersects(rects[1]) &&
          rects.allSatisfy { $0.width >= 100 && $0.height >= 100 && root.bounds.contains($0) }
      }
      let rects = frames(root)
      center.post(name: .tool, object: "single")
      let single = await until(4) { frames(root).count == 1 }
      let budget = m.engine.budget
      let cores = ProcessInfo.processInfo.activeProcessorCount
      let available = Int(os_proc_available_memory())
      let limit = budget.exportLimit(pixels: p.pixels.0 * p.pixels.1, available: available, heat: .normal, lowPower: false, large: true)
      let ok = paired && single && budget.conservative == gpu.conservative && (!gpu.conservative || limit == 1)
      return (ok, ["canvases": J(rects.count), "returnedToSingle": .bool(single),
                   "gpu": .str(gpu.dev.name), "cores": J(cores), "rawWorkers": J(budget.decoders(cores: cores)),
                   "previewCacheMiB": J(budget.previewBytes >> 20), "fullExportLimit": J(limit)])
    }),
    ("Zoom and movement are smooth (120Hz)", { [self] in let p = try need(), v = Viewport.shared; GPU.shared?.resetFrameStats(); let f0 = GPU.shared?.frames ?? 0, t = ms(); var ticks = 0; await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in let l = Link { ticks += 1; let e = (ms() - t) / 2000; v.zoom(p, CGPoint(x: v.size.width * (0.5 + 0.3 * sin(e * 9)), y: v.size.height / 2), (1 + sin(e * 12)) * 2 / v.z + 0.01); NotificationCenter.default.post(name: .redraw, object: nil); if e < 1 { return true }; k.resume(); return false }; l.start() }; let dt = ms() - t, fps = Double((GPU.shared?.frames ?? 0) - f0) / dt * 1000; let iv = (GPU.shared?.frameIntervals ?? []).sorted(); let p50 = iv.isEmpty ? 0 : iv[iv.count / 2], p95 = iv.isEmpty ? 0 : iv[Int(Double(iv.count - 1) * 0.95)], p99 = iv.isEmpty ? 0 : iv[Int(Double(iv.count - 1) * 0.99)], dropped = iv.filter { $0 > 10.5 }.count; v.reset(); return (fps > (sim ? 5 : 90), ["fps": round1(fps), "screenTicks": J(ticks), "p50Ms": round1(p50), "p95Ms": round1(p95), "p99Ms": round1(p99), "dropped": J(dropped)]) }),
    ("Looking closely shows every pixel", { [self] in let p = try need(), v = Viewport.shared; guard max(p.shot!.w, p.shot!.h) > 3000 else { return (nil, [:]) }; let t = ms(); v.zoom(p, CGPoint(x: v.size.width / 2, y: v.size.height / 2), 6); NotificationCenter.default.post(name: .redraw, object: nil); await until(60) { GPU.shared?.level(p.id) == 3 }; let n = GPU.shared?.size(p.id) ?? 0, e = ms() - t; await shot("4-zoom"); v.reset(); return (GPU.shared?.level(p.id) == 3 && n >= max(p.shot!.w, p.shot!.h), ["ms": J(Int(e)), "pixels": J(n)]) }),
    ("Border white balance", { [self] in let p = try need(), s = try await m.engine.pickWhite(p.eid!, 0.5, 0.5); m.pickBorder(p, 0.5, 0.5, all: false); let ok = await until(5) { p.s["WhiteBalance"]?.string == "Custom" }; await pause(0.3); m.prepare([p], ["WhiteBalance": "As Shot"]); return (ok && num(s, "Temperature") >= 2000, ["K": .num(num(s, "Temperature")), "tint": .num(num(s, "Tint"))]) }),
    ("Rotate and crop", { [self] in let p = try need(), was = p.rot, z = p.pixels; m.rotate([p]); let turned = p.pixels == (z.1, z.0); for _ in 0..<3 { m.rotate([p]) }; m.prepare([p], ["CropLeft": 0.1, "CropRight": 0.9, "CropTop": 0.1, "CropBottom": 0.9]); await pause(0.5); let c = p.pixels; return (turned && p.rot == was && abs(Double(c.0) / Double(z.0) - 0.8) < 0.01, ["full": .str("\(z.0)x\(z.1)"), "cropped": .str("\(c.0)x\(c.1)")]) }),
    ("The plug-in window opens", { [self] in let p = try need(), l = p.roll.photos.filter { $0.shot != nil }; await shot("3-photo"); for k in ["crop", "border"] { NotificationCenter.default.post(name: .tool, object: k); await shot("3-" + k); NotificationCenter.default.post(name: .tool, object: ""); await pause(0.6) }; let t = ms(); m.convert(l, active: p); await until(60) { m.panel != nil }; let e = ms() - t; guard let w = m.panel else { throw Fail("no window; " + m.lastError + (m.windows.isEmpty ? "" : " another window: " + m.windows[0].title)) }; await until(20) { !m.plugBusy && convertButton != nil }; let e2 = ms() - t; await shot("5-convert"); return (convertButton != nil, ["ms": J(Int(e)), "labelsMs": J(Int(e2)), "controls": J(w.nodes.count), "title": .str(w.title)]) }),
    ("The plug-in converts", { [self] in await until(10) { convertButton != nil }; guard let b = convertButton else { throw Fail("no convert button") }; let p = try need(), t = ms(); b.press(); await until(120) { p.roll.photos.allSatisfy(\.done) }; let e = ms() - t; await until(20) { !m.plugBusy }; await pause(0.5); await shot("6-edit")
      // Compare the live converted preview before cancelling the trial edit.
      guard let gpu = GPU.shared, let id = p.eid else { throw Fail("No converted preview") }
      let pic = try await m.engine.small(id), state = try await m.engine.photoState(id)
      let plan = Plan(state.prof, state.neutral, state.settings, state.look)
      let actual = gpu.read(pic, plan, pic.w, pic.h)
      let cpu = render(pic, plan, [0, 0, 1, 1], size: nil, space: .sRGB, stride: 4)
      guard !actual.isEmpty, actual.count == cpu.a.count else { throw Fail("Converted preview size mismatch") }
      let delta = diff(actual, [UInt8](cpu.a))
      return (p.done && delta.0 < 1, ["convertedMean": round2(delta.0), "convertedMax": J(delta.1), "ms": J(Int(e)), "photos": J(p.roll.photos.count), "red": .str(flat(p.s["ToneCurvePV2012Red"] ?? .null).prefix(6).map { J.fmt($0) }.joined(separator: ","))]) }),
    ("A slider changes the photo at once", { [self] in let f = { [self] in m.panel?.find { $0.kind == "slider" && !$0.hidden && !$0.off && ($0.s["max"]?.number ?? 0) >= 20 } }; await until(10) { f() != nil }; guard let s = f() else { throw Fail("no slider") }; let p = try need(), was = J.obj(p.s).text, v0 = s.value, t = ms(); var n = 0; s.held = true; for k in 1...20 { let v = Double(k); await s.slideNow(v); n += 1 }; s.endSlide(); let e = (ms() - t) / Double(n), changed = J.obj(p.s).text != was; await s.slideNow(v0)
      // Exercise the coalescing path used by SwiftUI as well as individual timing.
      s.held = true
      for k in 1...20 { s.slide(Double(k)) }
      s.slide(v0)
      s.endSlide()
      let drained = await until(5) { !s.busy && s.next == nil }
      return (changed && drained && s.value == v0, ["msPerStep": round1(e), "burstDrained": .bool(drained)]) }),
    ("Every tab of the window", { [self] in guard let w = m.panel, let t = w.tabs else { return (nil, ["note": "no tabs"]) }; let was = t.index; for i in 1...t.kids.count where i != was { t.s["index"] = J(i); t.send(J(i)); await pause(0.4); await shot("7-tab\(i)") }; t.s["index"] = J(was); t.send(J(was)); return (true, ["tabs": J(t.kids.count)]) }),
    ("Cancel puts everything back", { [self] in let p = try need(); m.engine.close("cancel"); let ok = await until(20) { m.windows.isEmpty && !m.plugBusy }; await until(5) { !p.done }; return (ok && !p.done, ["error": .str(m.lastError)]) }),
    ("Every format is written and read back", { [self] in
      try await checkExports(need())
    }),
    ("Full size, best quality", { [self] in let p = try need(); var x = ExportOptions(); x.format = .tiff; let t = ms(), u = try await m.write(p, x, number: 1), e = ms() - t, d = try Data(contentsOf: u, options: .alwaysMapped), s = CGImageSourceCreateWithData(d as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:], w = s[kCGImagePropertyPixelWidth] as? Int ?? 0, h = s[kCGImagePropertyPixelHeight] as? Int ?? 0, dep = s[kCGImagePropertyDepth] as? Int ?? 0; let ex = (s[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String; return (abs(w - p.pixels.0) < 3 && abs(h - p.pixels.1) < 3 && dep == 16, ["ms": J(Int(e)), "size": .str("\(w)x\(h) \(dep) bit"), "MBfile": J(d.count >> 20), "taken": .str(ex ?? "missing"), "colours": .str(s[kCGImagePropertyProfileName] as? String ?? "")]) }),
    ("DNG for Lightroom", { [self] in let p = try need(); var x = ExportOptions(); x.format = .dng; let t = ms(), u = try await m.write(p, x, number: 1), e = ms() - t, d = try Data(contentsOf: u, options: .alwaysMapped); guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { throw Fail("iOS cannot read it") }; let k = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] ?? [:]; return (k[kCGImagePropertyPixelWidth] != nil, ["ms": J(Int(e)), "MBfile": J(d.count >> 20), "type": .str(CGImageSourceGetType(s) as String? ?? ""), "iosReads": .str("\(k[kCGImagePropertyPixelWidth] ?? 0)x\(k[kCGImagePropertyPixelHeight] ?? 0)")]) }),
    ("The export screen", { [self] in let p = try need(); var o = ExportOptions(); o.format = .jxl; o.store(); m.choosing = p.roll.photos; await shot("8-export"); ExportOptions().store(); await pause(0.5); m.choosing = nil; await pause(0.8); return (true, [:]) }),
    ("Save to Photos", { [self] in let p = try need(), a = await PHPhotoLibrary.requestAuthorization(for: .addOnly); guard a == .authorized || a == .limited else { return (nil, ["note": .str("not allowed: \(a.rawValue)")]) }; var o: Obj = [:], good = true; for f in [Format.jpeg, .heic, .png, .tiff, .jxl, .dng] { var x = ExportOptions(); x.format = f; x.long = 800; let j = ExportJob([p], x, .photos); await m.run(j); let ok = j.failed.isEmpty && j.n == 1; o[f.ext] = .str(ok ? "saved" : j.failed.first ?? "?"); if !ok { good = false } }; return (good, o) }),
    ("Edits are kept", { [self] in let p = try need(); m.keep(p); await pause(1.2); await until(5) { p.snap != nil }; let f = try J(parse: Data(contentsOf: URL(fileURLWithPath: Model.dir("d/s/selftest.json")))), t = f["photos"][p.name]["snap"].string ?? "", s = try await m.engine.add(p.src, rot: p.rot, snap: t); await pause(0.3); let again = await m.engine.snap([s.id])[s.id]; m.engine.remove(s.id); return (t.count > 10 && again == t, ["characters": J(t.count)]) }),
    ("Sync with another device", { [self] in
      let file = try need().src.file, name = "DSCF0001.raf", folder = Model.dir("d/raw/synctest"), fm = FileManager.default
      m.syncTesting = true
      defer { m.syncTesting = false; m.path = [] }
      @MainActor func wipe() async {
        if let r = m.rolls.first(where: { $0.id == "synctest" }) { m.delete(r) }
        _ = try? await SyncClient.request(method: "POST", path: "/sync/delete?id=synctest", body: Data())
      }
      await wipe()
      do {
        // this device: a new roll is sent by itself, then an edit
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try fm.copyItem(atPath: file, toPath: folder + "/" + name)
        let a = Roll("synctest", "Sync check")
        a.updatedAt = Model.stamp
        m.rolls.insert(a, at: 0)
        let t0 = ms()
        m.arrived(a, last: true)
        await until(900) { a.upload == nil && a.coming == 0 && a.photos.first?.shot != nil }
        guard a.cloud.contains(name), let p = a.photos.first else { throw Fail("The photo did not reach the mini PC") }
        let sent = ms() - t0
        m.rotate([p])
        let turned = p.rot
        await until(20) { a.saved[name]?.rot == turned }
        _ = await a.upload?.value
        let edit = a.saved[name]
        // the other device: knows nothing, sees the roll, then fetches it
        m.delete(a)
        guard await m.syncAll(), let b = m.rolls.first(where: { $0.id == "synctest" }) else { throw Fail(m.syncIssue ?? "The roll did not come back") }
        b.paused = true
        let listed = b.ghosts == [name] && b.previews[name].flatMap { UIImage(data: $0) } != nil && b.saved[name]?.rot == turned && b.saved[name]?.snap == edit?.snap
        m.path = []
        m.current = nil
        await pause(0.6)
        await shot("10-cloud-rolls")
        m.path = [.roll(b)]
        m.open(b)
        await shot("10-cloud")
        let t1 = ms(), got = await m.fetchSelected(b, names: [name])?.value ?? false, fetched = ms() - t1
        let same = try got && Data(contentsOf: URL(fileURLWithPath: folder + "/" + name), options: .alwaysMapped) == Data(contentsOf: URL(fileURLWithPath: file), options: .alwaysMapped)
        await until(60) { b.photos.first?.shot != nil }
        await pause(1.2)
        await m.flush()
        // Verify converted/user thumbnail upload + rough-positive preview endpoint
        let thumbData = b.previews[name] ?? Data()
        if thumbData.count > 100 { try? await SyncClient.uploadThumb(rollId: "synctest", name: name, jpeg: thumbData, rot: 0) }
        // looking at a photo must not count as an edit, or it would replace a real one
        let quiet = b.photos.first?.rot == turned && b.saved[name]?.updatedAt == edit?.updatedAt
        // an edit that arrives while the photo is open
        if let q = b.photos.first { m.rotate([q]) }
        await until(20) { b.saved[name]?.rot != turned }
        _ = await b.upload?.value
        let (_, data) = try await SyncClient.request(path: "/sync/roll?id=synctest")
        let back = try J(parse: data)["photos"][name]["rot"].int == (turned + 1) & 3
        // an edit from the other device that arrives while this one is still reading the photo
        var late = false
        if let q = b.photos.first, let first = edit?.snap {
          m.prepare([q], ["WhiteBalance": .str("Custom"), "Temperature": .num(4321), "Tint": .num(7)])
          await until(20) { b.saved[name]?.snap != first }
          _ = await b.upload?.value
          m.removeDownloads(b)
          let emptied = b.photos.isEmpty && b.ghosts == [name] && !fm.fileExists(atPath: folder + "/" + name)
          try fm.copyItem(atPath: file, toPath: folder + "/" + name)
          m.scan(b)
          m.loadLocalPhotos(b)
          let time = (b.saved[name]?.updatedAt ?? 0) + 1000, rot = (turned + 2) & 3
          let other: Obj = ["rot": J(rot), "turned": .bool(true), "snap": .str(first), "updatedAt": .num(Double(time)), "hasRaw": .bool(true)]
          let different = b.saved[name]?.snap != first && b.photos.first?.shot == nil
          m.applyMergedRoll(b, remote: .obj(["id": .str("synctest"), "updatedAt": .num(Double(time)), "photos": .obj([name: .obj(other)])]))
          await until(60) { b.photos.first?.shot != nil }
          await pause(1.2)
          await m.flush()
          let p = b.photos.first, held = await m.engine.snap([p?.eid ?? 0]).values.first
          late = emptied && different && p?.rot == rot && held == first && b.saved[name]?.snap == first && b.saved[name]?.updatedAt == time
        }
        await wipe()
        let gone = await m.syncAll() && !m.rolls.contains { $0.id == "synctest" }
        return (listed && same && quiet && back && late && gone, ["listed": .bool(listed), "sameFile": .bool(same), "lookingIsNoEdit": .bool(quiet), "editCameBack": .bool(back), "lateEditWins": .bool(late), "deleted": .bool(gone),
          "sendSeconds": round1(sent / 1000), "fetchSeconds": round1(fetched / 1000), "address": .str(m.server.hasPrefix("https") ? "https" : "http")])
      } catch {
        await wipe()
        throw error
      }
    }),
    ("Download an album, pause, resume, Wi-Fi only, preview drafts", { [self] in
      let file = try need().src.file, names = (1...4).map { "DSCF000\($0).raf" }, folder = Model.dir("d/raw/synctest"), fm = FileManager.default
      let setting = UserDefaults.standard.object(forKey: "downloads.wifiOnly")
      m.syncTesting = true
      defer {
        PhotoNetwork.shared.pretend(nil)
        UserDefaults.standard.set(setting, forKey: "downloads.wifiOnly")
        m.syncTesting = false; m.path = []
      }
      @MainActor func wipe() async {
        if let r = m.rolls.first(where: { $0.id == "synctest" }) { m.delete(r) }
        _ = try? await SyncClient.request(method: "POST", path: "/sync/delete?id=synctest", body: Data())
      }
      await wipe()
      do {
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for n in names { try fm.copyItem(atPath: file, toPath: folder + "/" + n) }
        let a = Roll("synctest", "Download check")
        a.updatedAt = Model.stamp
        m.rolls.insert(a, at: 0)
        m.arrived(a, last: true)
        await until(300) { a.upload == nil && a.coming == 0 && a.photos.count == 4 && a.photos.allSatisfy { $0.shot != nil } }
        guard names.allSatisfy(a.cloud.contains) else { throw Fail("The photos did not reach the mini PC") }
        m.delete(a)
        guard await m.syncAll(), let b = m.rolls.first(where: { $0.id == "synctest" }) else { throw Fail(m.syncIssue ?? "The roll did not come back") }
        // opening an album brings thumbnails, never the originals by itself
        m.path = [.roll(b)]
        m.open(b)
        await until(60) { !b.loadingPreviews && b.previews.count == 4 }
        await pause(1.5)
        let thumbsOnly = b.previews.count == 4 && b.photos.isEmpty && !m.downloadingRolls.contains(b.id)
        await shot("11-album")
        // a draft on a thumbnail: kept, added once, limited
        let key = b.id + "/" + names[0]
        UserDefaults.standard.set(try JSONEncoder().encode(ThumbnailDraft(exposure: 1, contrast: 0.2, warmth: -0.1, saturation: 0.5)), forKey: ThumbnailDraft.key(key))
        var drafted = false
        if let d = ThumbnailDraft.read(key), var q = FilmPrint(text: "") ?? m.current?.filmLab?.print.flatMap(FilmPrint.init(text:)) ?? roll?.photos.lazy.compactMap({ $0.filmLab?.print }).compactMap(FilmPrint.init(text:)).first {
          q[.exposure] = 1.5; q[.contrast] = 0; d.apply(&q)
          drafted = q[.exposure] == 2 && abs(q[.contrast] - 0.2) < 1e-6
        } else { drafted = ThumbnailDraft.read(key)?.contrast == 0.2 }
        ThumbnailDraft.forget(key)
        drafted = drafted && ThumbnailDraft.read(key) == nil
        // Download All, pause while the first are on their way, and resume at once: none may get lost
        var over = false
        let first = m.fetchOriginals(b)
        await until(20) { !b.fractions.isEmpty || !b.photos.isEmpty }
        let total = b.downloadBatchTotal
        m.pauseDownloads(b)
        let held = b.heldDownloads
        let second = m.fetchSelected(b, names: held)
        await until(120) { if b.downloadProgress > Double(max(1, b.downloadBatchTotal)) + 0.001 { over = true }; return !m.downloadingRolls.contains(b.id) }
        _ = await first?.value; _ = await second?.value
        let want = try fm.attributesOfItem(atPath: file)[.size] as? Int
        let whole = try names.allSatisfy { try fm.fileExists(atPath: folder + "/" + $0) && fm.attributesOfItem(atPath: folder + "/" + $0)[.size] as? Int == want }
        let resumed = whole && b.ghosts.isEmpty && total == 4 && !over
        await until(120) { b.photos.count == 4 && b.photos.allSatisfy { $0.shot != nil } }
        // Wi-Fi only without Wi-Fi: wait, do not fail. When Wi-Fi is back it goes on by itself
        // a photo whose edit is still being saved stays, so ask until all are gone
        await until(60) { m.removeDownloads(b); return b.photos.isEmpty }
        UserDefaults.standard.set(true, forKey: "downloads.wifiOnly")
        PhotoNetwork.shared.pretend(false)
        let third = m.fetchSelected(b, names: [names[0], names[1]])
        await pause(2.5)
        let waited = b.waitingWiFi && b.photos.isEmpty && m.downloadingRolls.contains(b.id)
        await shot("11-waiting")
        PhotoNetwork.shared.pretend(true)
        let arrived = await third?.value ?? false
        let chosen = Set(b.photos.map(\.name)) == Set(names.prefix(2)) && b.ghosts.count == 2
        await until(60) { b.photos.allSatisfy { $0.shot != nil } }
        await wipe()
        return (thumbsOnly && drafted && resumed && waited && arrived && chosen, ["thumbnailsOnly": .bool(thumbsOnly), "draft": .bool(drafted), "resumed": .bool(resumed), "heldAtPause": J(held.count), "waitedForWiFi": .bool(waited), "onlyChosen": .bool(arrived && chosen)])
      } catch {
        await wipe()
        throw error
      }
    }),
    ("A whole roll of 36", { [self] in guard let r = roll else { throw Fail("no roll") }; let d = Model.dir("d/raw/selftest"), src = r.photos.map(\.src.file); guard !src.isEmpty, src.count <= 36 else { throw Fail("No usable sample roll") }; for k in r.photos.count..<36 { try FileManager.default.copyItem(atPath: src[k % src.count], toPath: d + String(format: "/DSCF1%02d.raf", k)) }; let t = ms(); m.arrived(r, last: true); await until(300) { r.coming == 0 && r.photos.allSatisfy { $0.shot != nil || $0.failed != nil } }; let e = ms() - t; for (k, p) in r.photos.enumerated() where k % 5 == 3 && p.shot != nil { m.rotate([p]) }; m.path = [.roll(r)]; m.current = nil; await until(10) { r.photos.allSatisfy { $0.thumb != nil } }; let bad = r.photos.filter { $0.failed != nil }.count; await shot("2-roll"); NotificationCenter.default.post(name: .tool, object: "select"); await shot("2-select"); NotificationCenter.default.post(name: .tool, object: ""); m.path = []; await pause(0.5); await shot("1-rolls"); return (r.photos.count == 36 && bad == 0, ["ms": J(Int(e)), "perPhoto": J(Int(e / 34)), "failed": J(bad)]) }),
    ("Exporting ten", { [self] in guard let r = roll else { throw Fail("no roll") }; let l = Array(r.photos.filter { $0.shot != nil }.prefix(10)); var x = ExportOptions(); x.long = 2048; let j = ExportJob(l, x, .files), t = ms(); await m.produce(j); let elapsed = ms() - t
      let ordered = j.files.map { $0.deletingPathExtension().lastPathComponent } == l.map(\.title)
      let stopped = ExportJob(l, x, .files)
      stopped.stop = true
      await m.produce(stopped)
      let ok = l.count == 10 && ordered && j.failed.isEmpty && stopped.n == 0 && stopped.files.isEmpty
      return (ok, ["peakLanes": J(j.peakLanes), "ordered": .bool(ordered), "perPhotoMs": J(Int(elapsed / Double(max(1, l.count)))), "failed": .str(j.failed.first ?? "")]) }),
    // MARK: Hardware Potential & Optimization Lab
    ("Lab 1: Metal GPU Roofline & UMA Bandwidth", { [self] in
      guard let gp = GPUPipeline.shared else { return (false, ["error": .str(GPUPipeline.initError ?? "no Metal")]) }
      let roof = await Task.detached { gp.benchmarkRoofline() }.value
      let cpuBW = await Task.detached { nr_bench_memcpy(32 << 20, 8) }.value
      return (roof.umaGBps > 0, ["fp16TFLOPS": round2(roof.fp16TFLOPS), "fp32TFLOPS": round2(roof.fp32TFLOPS), "gpuGBps": round1(roof.umaGBps), "cpuGBps": round1(cpuBW)])
    }),
    ("Lab 2: CPU Core Scaling (P-cores vs E-cores)", { [self] in
      let p = try need()
      guard let q = m.plan(p), let id = p.eid else { throw Fail("Missing preview") }
      let pic = try await m.engine.small(id)
      let cores = ProcessInfo.processInfo.activeProcessorCount
      let sweep = Array(Set([1, 2, min(4, cores), cores])).sorted()
      let res = await Task.detached { () -> [(Int, Double)] in
        let n = pic.w * pic.h
        let inp = UnsafeMutablePointer<Float>.allocate(capacity: n * 3)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: n * 3)
        defer { inp.deallocate(); out.deallocate() }
        nr_cut(pic.p, Int32(pic.w), Int32(pic.h), 0, 0, Int32(pic.w), Int32(pic.h), Int32(pic.w), Int32(pic.h), inp)
        let old = nr_cores
        defer { nr_cores = old }
        var times: [(Int, Double)] = []
        for c in sweep {
          nr_cores = Int32(c)
          // Warmup
          q.with { nr_render($0, inp, out, n) }
          let t0 = ms()
          for _ in 0..<4 { q.with { nr_render($0, inp, out, n) } }
          times.append((c, (ms() - t0) / 4.0))
        }
        return times
      }.value
      let t1 = res.first?.1 ?? 1
      var info: Obj = [:]
      for (c, t) in res { info["c\(c)"] = .str("\(Int(t.rounded()))ms (\(String(format: "%.2f", t1 / max(0.1, t)))x)") }
      return (true, info)
    }),
    ("Lab 3: GPU vs CPU Demosaic & 24MP Develop Shootout", { [self] in
      let p = try need(), i = p.eid!
      guard let gp = GPUPipeline.shared, let q = m.plan(p) else { return (false, ["error": .str(GPUPipeline.initError ?? "no Metal")]) }
      let st = try await m.engine.photoState(i)
      let crop = st.info.crop
      let eng = m.engine!
      let res: (g1: Double, g3: Double, gDev: Double, c1: Double, c3: Double, cDev: Double, meanD: Double, maxD: Int) = try await eng.raw.run {
        // GPU 1-pass & 3-pass demosaic + full-res 24MP develop
        let tg1 = ms()
        guard try eng.withRawSensor(st.src.file, { s, _ in gp.demosaicTexture(s, quality: 0, mipmapped: false) }) != nil else { throw Fail("GPU 1-pass failed") }
        let g1 = ms() - tg1
        let tg3 = ms()
        guard let dm3 = try eng.withRawSensor(st.src.file, { s, _ in gp.demosaicTexture(s, quality: 1, mipmapped: false) }) else { throw Fail("GPU demosaic failed") }
        let g3 = ms() - tg3
        let tgDev = ms()
        guard let gBmp = gp.developBitmap(tex: dm3.tex, texScale: dm3.scale, plan: q, crop: crop, long: nil, rot: 0, space: .p3, bits: 8, channels: 4, sharpen: 0.5) else { throw Fail("GPU develop failed") }
        let gDev = ms() - tgDev
        // CPU 1-pass, 3-pass demosaic + full-res 24MP develop reference
        var c1 = 0.0, c3 = 0.0, cDev = 0.0
        let cBmp: Data = try eng.withRaw(st.src.file) { h, _ in
          var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]
          let tc1 = ms(); guard nr_raw_full(h.h, 0, &w, &k, &sc) != nil else { throw Fail("CPU 1-pass failed") }; c1 = ms() - tc1
          let tc3 = ms(); guard let px = nr_raw_full(h.h, 1, &w, &k, &sc) else { throw Fail("CPU demosaic failed") }; c3 = ms() - tc3
          let tcD = ms()
          var o = Data(count: crop[2] * crop[3] * 4)
          let mm = Space.p3.matrix.map(Float.init)
          var d = NRDevelop(); d.px = px; d.w = w; d.h = k; d.scale = (sc[0], sc[1], sc[2]); d.crop = (Int32(crop[0]), Int32(crop[1]), Int32(crop[2]), Int32(crop[3])); d.rot = 0; d.W = Int32(crop[2]); d.H = Int32(crop[3]); d.sharpen = 0.5; d.M = (mm[0], mm[1], mm[2], mm[3], mm[4], mm[5], mm[6], mm[7], mm[8]); d.curve = Space.p3.curve; d.bits = 8; d.stride = 4
          q.with { qp in o.withUnsafeMutableBytes { _ = nr_develop(&d, qp, $0.baseAddress!, nil) } }
          cDev = ms() - tcD
          return o
        }
        // Sample accuracy diff across strided pixels for fast exact check
        var sum = 0, mx = 0, cnt = 0
        gBmp.data.withUnsafeBytes { gb in cBmp.withUnsafeBytes { cb in
          let step = max(4, (min(gb.count, cb.count) / 4 / 200000) * 4)
          var idx = 0
          while idx + 3 < min(gb.count, cb.count) {
            for ch in 0..<3 { let dd = abs(Int(gb[idx + ch]) - Int(cb[idx + ch])); sum += dd; if dd > mx { mx = dd }; cnt += 1 }
            idx += step
          }
        } }
        return (g1, g3, gDev, c1, c3, cDev, Double(sum) / Double(max(1, cnt)), mx)
      }
      let mp = Double(crop[2] * crop[3]) / 1e6
      let gTotal = res.g3 + res.gDev, cTotal = res.c3 + res.cDev
      return (res.meanD < 2.0, [
        "MP": round1(mp),
        "gpu1PassMs": J(Int(res.g1)), "cpu1PassMs": J(Int(res.c1)),
        "gpu3PassMs": J(Int(res.g3)), "cpu3PassMs": J(Int(res.c3)),
        "gpuDevMs": J(Int(res.gDev)), "cpuDevMs": J(Int(res.cDev)),
        "devSpeedup": .str("\(String(format: "%.1f", res.cDev / max(0.5, res.gDev)))x"),
        "totalSpeedup": .str("\(String(format: "%.1f", cTotal / max(0.5, gTotal)))x"),
        "meanDiff": round2(res.meanD), "maxDiff": J(res.maxD)
      ])
    }),
    ("Lab 4: Export Concurrency Sweep (1 vs 2 vs 3 lanes)", { [self] in
      guard let r = roll else { throw Fail("no roll") }
      let n = sim ? 3 : 6
      let l = Array(r.photos.filter { $0.shot != nil }.prefix(n))
      var x = ExportOptions(); x.format = .heic; x.depth["HEIC"] = 10; x.long = 2048
      var info: Obj = [:]
      var passed = l.count == n
      for lanes in 1...(m.engine.budget.conservative ? 2 : 3) {
        let j = ExportJob(l, x, .files), t0 = ms()
        await m.produce(j, lanes: lanes)
        passed = passed && j.failed.isEmpty && Set(j.files).count == l.count
        let per = Int((ms() - t0) / Double(max(1, l.count)))
        info["lanes\(lanes)"] = .str("\(per)ms/photo (\(j.peakLanes) active, \(j.failed.count) errors)")
      }
      // Also test full-size 24MP heterogeneous GPU+CPU dual-engine batch (2 lanes vs 1 lane)
      let fN = sim ? 2 : 4
      let fl = Array(r.photos.filter { $0.shot != nil }.prefix(fN))
      var fx = ExportOptions(); fx.format = .jpeg; fx.long = 0
      let j1 = ExportJob(fl, fx, .files), tf1 = ms(); await m.produce(j1, lanes: 1); let p1 = Int((ms() - tf1) / Double(max(1, fl.count)))
      if m.engine.budget.conservative {
        info["full24MP_1lane"] = .str("\(p1)ms/photo")
        return (passed && j1.failed.isEmpty && Set(j1.files).count == fN, info)
      }
      let j2 = ExportJob(fl, fx, .files), tf2 = ms(); await m.produce(j2, lanes: 2); let p2 = Int((ms() - tf2) / Double(max(1, fl.count)))
      info["full24MP_1lane"] = .str("\(p1)ms/photo")
      info["full24MP_hetero2lane"] = .str("\(p2)ms/photo (\(String(format: "%.2f", Double(p1) / max(1.0, Double(p2))))x)")
      return (passed && j1.failed.isEmpty && j2.failed.isEmpty && Set(j1.files).count == fN && Set(j2.files).count == fN, info)
    }),
    ("Lab 5: 100% Local Offline Mode & Universal DCP Pack", { [self] in
      let eng = m.engine!
      let packCount = await Task.detached { eng.loadDCPPack() }.value
      let previous = nr_net_is_offline()
      nr_net_offline(1)
      defer { nr_net_offline(previous) }
      let tState = ms()
      let st = Reply(nr_net_state()), bd = Reply.get("/bundle")
      let bootCacheMs = ms() - tState
      let p = try need()
      var x = ExportOptions(); x.format = .jpeg; x.long = 1200
      let tExp = ms()
      let u = try await m.write(p, x, number: 1)
      let expMs = ms() - tExp
      let ok = packCount > 0 && nr_net_cached(Engine.packPath) != 0 && st.code == 200 && bd.code == 200 && FileManager.default.fileExists(atPath: u.path) && bootCacheMs < 50
      return (ok, ["dcpPackCameras": J(packCount), "localCacheMs": round1(bootCacheMs), "offlineExportMs": J(Int(expMs)), "offlineFlag": J(Int(nr_net_is_offline()))])
    }),
    ("Lab 6: Colour Accuracy, Resolution & Edge Cases", { [self] in
      let p = try need(), i = p.eid!
      guard let gp = GPUPipeline.shared else { return (false, ["error": .str(GPUPipeline.initError ?? "no Metal")]) }
      let st = try await m.engine.photoState(i), eng = m.engine!
      let q = Plan(st.prof, st.neutral, st.settings, st.look)
      let res: (spacesMaxMean: Double, rotsMaxMean: Double, res1200PSNR: Double, res1200Mean: Double, edgesOK: Bool, detail: String) = try await eng.raw.run {
        guard let dm1 = try eng.withRawSensor(st.src.file, { s, _ in gp.demosaicTexture(s, quality: 0, mipmapped: false) }) else { throw Fail("GPU demosaic failed") }
        // Reference full 3-pass CPU demosaic (kept locked for entire comparison so px3 lifetime is 100% guaranteed)
        return try eng.withRaw(st.src.file) { h, _ in
          var w3: Int32 = 0, h3: Int32 = 0, sc3: [Float] = [0, 0, 0]
          guard let px3 = nr_raw_full(h.h, 1, &w3, &h3, &sc3) else { throw Fail("CPU 3-pass failed") }
          func cpuDev(_ crop: [Int], _ long: Int?, _ rot: Int, _ sp: Space, _ sh: Double, _ plan: Plan) -> Engine.Bitmap {
            let cw = crop[2], ch = crop[3], f = long.map { min(1.0, Double($0) / Double(max(cw, ch))) } ?? 1.0
            var W = max(1, Int((Double(cw) * f).rounded())), H = max(1, Int((Double(ch) * f).rounded()))
            if rot & 1 == 1 { swap(&W, &H) }
            var o = Data(count: W * H * 4)
            let mm = sp == .proPhoto ? [Float(1),0,0,0,1,0,0,0,1] : sp.matrix.map(Float.init)
            var d = NRDevelop(); d.px = px3; d.w = w3; d.h = h3; d.scale = (sc3[0], sc3[1], sc3[2]); d.crop = (Int32(crop[0]), Int32(crop[1]), Int32(cw), Int32(ch)); d.rot = Int32(rot); d.W = Int32(W); d.H = Int32(H); d.sharpen = Float(sh); d.M = (mm[0],mm[1],mm[2],mm[3],mm[4],mm[5],mm[6],mm[7],mm[8]); d.curve = sp.curve; d.bits = 8; d.stride = 4
            plan.with { qp in o.withUnsafeMutableBytes { _ = nr_develop(&d, qp, $0.baseAddress!, nil) } }
            return Engine.Bitmap(w: W, h: H, bits: 8, channels: 4, data: o)
          }
          func stats(_ a: Data, _ b: Data) -> (mean: Double, psnr: Double) {
            let n = min(a.count, b.count); var sum = 0.0, sq = 0.0, cnt = 0
            a.withUnsafeBytes { ab in b.withUnsafeBytes { bb in
              var idx = 0
              while idx + 3 < n {
                for ch in 0..<3 { let dd = Double(abs(Int(ab[idx + ch]) - Int(bb[idx + ch]))); sum += dd; sq += dd * dd; cnt += 1 }
                idx += 4
              }
            } }
            let mse = sq / max(1.0, Double(cnt))
            return (sum / max(1.0, Double(cnt)), mse > 0 ? 10.0 * log10(255.0 * 255.0 / mse) : 99.9)
          }
          // 1. All 4 colour spaces (sRGB, Display P3, AdobeRGB, ProPhotoRGB with ISO ROMM toe) at 1200px cropped 80%
          let cr = st.info.crop
          let cr80 = [cr[0] + cr[2] / 10, cr[1] + cr[3] / 10, cr[2] * 8 / 10, cr[3] * 8 / 10]
          var maxSpMean = 0.0, psnr1200 = 99.9, mean1200 = 0.0
          for sp in Space.allCases {
            guard let gb = gp.developBitmap(tex: dm1.tex, texScale: dm1.scale, plan: q, crop: cr80, long: 1200, rot: 0, space: sp, bits: 8, channels: 4, sharpen: 0.5) else { throw Fail("GPU \(sp) failed") }
            let cb = cpuDev(cr80, 1200, 0, sp, 0.5, q)
            guard gb.w == cb.w, gb.h == cb.h else { throw Fail("size mismatch \(sp)") }
            let st0 = stats(gb.data, cb.data)
            maxSpMean = max(maxSpMean, st0.mean)
            if sp == .p3 { psnr1200 = st0.psnr; mean1200 = st0.mean }
          }
          // 2. All 4 rotations (0, 90, 180, 270) + tight crop
          var maxRotMean = 0.0
          let crTight = [cr[0] + cr[2] / 4, cr[1] + cr[3] / 5, cr[2] / 2, cr[3] / 2]
          for rot in 0..<4 {
            guard let gb = gp.developBitmap(tex: dm1.tex, texScale: dm1.scale, plan: q, crop: crTight, long: 800, rot: rot, space: .p3, bits: 8, channels: 4, sharpen: 0.5) else { throw Fail("GPU rot \(rot) failed") }
            let cb = cpuDev(crTight, 800, rot, .p3, 0.5, q)
            guard gb.w == cb.w, gb.h == cb.h else { throw Fail("rot \(rot) size mismatch") }
            maxRotMean = max(maxRotMean, stats(gb.data, cb.data).mean)
          }
          // 3. Edge cases: tiny 64x64 crop, sharpen 0 & 1, grayscale + duplicate-X spline curve
          var edgeS = st.settings; edgeS["ConvertToGrayscale"] = true; edgeS["ToneCurvePV2012"] = .arr([J(0), J(0), J(128), J(128), J(128), J(128), J(255), J(255)])
          let edgePlan = Plan(st.prof, st.neutral, edgeS, st.look)
          let crTiny = [cr[0] + 100, cr[1] + 100, 64, 64]
          guard let gTiny = gp.developBitmap(tex: dm1.tex, texScale: dm1.scale, plan: edgePlan, crop: crTiny, long: nil, rot: 1, space: .sRGB, bits: 8, channels: 4, sharpen: 1.0),
                let gNoSh = gp.developBitmap(tex: dm1.tex, texScale: dm1.scale, plan: edgePlan, crop: crTiny, long: nil, rot: 0, space: .sRGB, bits: 8, channels: 4, sharpen: 0.0) else { throw Fail("edge case failed") }
          let cTiny = cpuDev(crTiny, nil, 1, .sRGB, 1.0, edgePlan)
          let tinyDiff = stats(gTiny.data, cTiny.data).mean
          let noSharpDiff = stats(gNoSh.data, cpuDev(crTiny, nil, 0, .sRGB, 0, edgePlan).data).mean
          let edgesOK = gTiny.w == 64 && gTiny.h == 64 && gNoSh.w == 64 && gNoSh.h == 64 && tinyDiff < 1.0 && noSharpDiff < 1.0
          // 4. The plug-in's Frontier colour model and Pre-Saturation, on the chip and on the processor
          var frontierS = st.settings; for (k, v) in [("RedHue", 15), ("RedSaturation", -10), ("BlueHue", -15), ("Saturation", -20)] { frontierS[k] = J(v) }
          let frontier = Plan(st.prof, st.neutral, frontierS, st.look)
          guard frontier.M != Plan(st.prof, st.neutral, st.settings, st.look).M || q.plain else { throw Fail("the colour model changed nothing") }
          guard let gF = gp.developBitmap(tex: dm1.tex, texScale: dm1.scale, plan: frontier, crop: cr, long: 800, rot: 0, space: .p3, bits: 8, channels: 4, sharpen: 0) else { throw Fail("colour model failed") }
          let modelDiff = stats(gF.data, cpuDev(cr, 800, 0, .p3, 0, frontier).data).mean
          guard modelDiff < 0.8 else { throw Fail("colour model differs by \(modelDiff)") }
          return (maxSpMean, maxRotMean, psnr1200, mean1200, edgesOK, "tinyDiff=\(String(format: "%.2f", tinyDiff))")
        }
      }
      let ok = res.spacesMaxMean < 0.8 && res.rotsMaxMean < 0.8 && res.res1200PSNR > 50.0 && res.edgesOK
      return (ok, ["all4SpacesMaxMean": round2(res.spacesMaxMean), "all4RotsMaxMean": round2(res.rotsMaxMean), "crop1200PSNR": round1(res.res1200PSNR), "crop1200Mean": round2(res.res1200Mean), "edges": .str(res.edgesOK ? "ok (\(res.detail))" : "fail")])
    }),
    ("Lab 7: Built-in Film Lab, Framing, Versions & Compare", { [self] in
      let p = try need()
      guard let gpu = GPU.shared, let id = p.eid else { throw Fail("no Metal") }
      let origS = p.s, origFraming = p.framing, origRecipe = p.filmLab, origVersions = p.versions
      defer {
        p.s = origS; p.framing = origFraming; p.filmLab = origRecipe; p.versions = origVersions
        p.done = Model.converted(flat(origS["ToneCurvePV2012Red"] ?? .null))
        m.engine.prepare([id], origS)
      }
      // 1. Built-in Film Lab analysis + GPU/CPU curve parity + slider adjustment + B&W
      let tA = ms()
      let analysis = try await m.engine.analyzeNegative(id, borderBuffer: 6)
      let analyzeMs = ms() - tA
      var recipe = FilmLab.Recipe(toneProfile: .standard, brightness: 8, contrast: 12, warmth: 6, analysis: analysis)
      m.updateFilmLab(p, recipe: recipe)
      let pic = try await m.engine.small(id)
      guard let q = m.plan(p) else { throw Fail("no FilmLab plan") }
      let gPix = gpu.read(pic, q, pic.w, pic.h)
      let cPix = render(pic, q, [0, 0, 1, 1], size: nil, space: .sRGB, stride: 4)
      let flDelta = diff(gPix, [UInt8](cPix.a))
      let flOK = p.done && analysis.densitySpan > 0.1 && !gPix.isEmpty && flDelta.0 < 1.0

      // 1b. Film Lab 2: learn the film, the same colours from the graphics chip and the processor, and back to Classic
      let tF = ms(), (scan, cam) = try await m.engine.scanFilm(id); var print2 = filmPrints([(scan, cam)]).prints[0]; print2.look = .kodak; print2[.warmth] = 0.2
      let learnMs = ms() - tF
      var recipe2 = recipe; recipe2.print = print2.text; m.updateFilmLab(p, recipe: recipe2)
      guard let q2 = m.plan(p) else { throw Fail("no Film Lab 2 plan") }
      let film2 = diff(gpu.read(pic, q2, pic.w, pic.h), [UInt8](render(pic, q2, [0, 0, 1, 1], size: nil, space: .sRGB, stride: 4).a))
      recipe2.print = nil; m.updateFilmLab(p, recipe: recipe2); let classicOK = m.plan(p)?.plain == false
      recipe.print = print2.text; m.updateFilmLab(p, recipe: recipe)
      let film2OK = q2.plain && film2.0 < 1.0 && classicOK && m.plan(p)?.plain == true

      // 1c. Scan Detail: the same full-size colours from the graphics chip and the processor
      let sharpDiff: Double = try await m.engine.raw.run { [engine = self.m.engine!, file = p.src.file] in guard let gp = GPUPipeline.shared else { return 0 }
        guard let dm = try engine.withRawSensor(file, { s, _ in gp.demosaicTexture(s, quality: NR_FILM + 70 + NR_TEXTURE, mipmapped: false) }) else { throw Fail("Scan Detail failed on the graphics chip") }
        return try engine.withRaw(file) { h, _ in var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]; guard let px = nr_raw_full(h.h, NR_FILM + 70 + NR_TEXTURE, &w, &k, &sc), let up = gp.uploadDemosaiced(px, w: Int(w), h: Int(k), scale: sc) else { throw Fail("Scan Detail failed on the processor") }
          let at = [Int(w) / 3, Int(k) / 3, 640, 640], pics = [dm, up].map { gp.developBitmap(tex: $0.tex, texScale: $0.scale, plan: q2, crop: at, long: nil, rot: 0, space: .p3, bits: 8, channels: 4, sharpen: 0) }
          guard let a = pics[0], let b = pics[1] else { throw Fail("develop") }; return diff([UInt8](a.data), [UInt8](b.data)).0 } }

      // 2. Pro Framing (straighten + stretch) through 8-bit JPEG, HEIC texture and 16-bit TIFF paths
      p.framing = Framing(angle: 7.5, stretch: 12)
      m.engine.prepare([id], p.s)
      var jx = ExportOptions(); jx.format = .jpeg; jx.long = 1000
      let ju = try await m.write(p, jx, number: 1)
      let (jImg, _) = read(try Data(contentsOf: ju))
      var hx = ExportOptions(); hx.format = .heic; hx.long = 1000
      let hu = try await m.write(p, hx, number: 1)
      let (hImg, _) = read(try Data(contentsOf: hu))
      var tx = ExportOptions(); tx.format = .tiff; tx.long = 800
      let tu = try await m.write(p, tx, number: 2)
      let (tImg, _) = read(try Data(contentsOf: tu))
      let frameOK = (hImg?.width ?? 0) > 100 && (jImg?.width ?? 0) > 100 && (tImg?.width ?? 0) > 100 && tImg?.bitsPerComponent == 16

      // 3. Named Edit Versions (save -> mutate -> restore) & A/B Compare toggle
      try await m.saveVersion(p, name: "FilmLab Check")
      guard let savedVer = p.versions.last else { throw Fail("version not saved") }
      recipe.filmType = .bw
      m.updateFilmLab(p, recipe: recipe)
      p.framing = Framing()
      let bwWas = p.s["ConvertToGrayscale"]?.bool == true
      try await m.restoreVersion(savedVer, to: p)
      let restoredOK = bwWas && p.framing == Framing(angle: 7.5, stretch: 12) && p.filmLab?.filmType == .color && p.filmLab?.print == print2.text
      NotificationCenter.default.post(name: .tool, object: "compare")
      await pause(0.25)
      NotificationCenter.default.post(name: .tool, object: "single")
      await pause(0.15)
      return (flOK && film2OK && sharpDiff < 0.5 && frameOK && restoredOK, [
        "analyzeMs": round1(analyzeMs),
        "stops": round1(analysis.estimatedStops),
        "filmLabMean": round2(flDelta.0),
        "filmLab2Mean": round2(film2.0),
        "scanDetailMean": round2(sharpDiff),
        "filmLab2LearnMs": round1(learnMs),
        "frameJPEG": .str(jImg.map { "\($0.width)x\($0.height)" } ?? "fail"),
        "frameTIFF16": .str(tImg.map { "\($0.width)x\($0.height)" } ?? "fail"),
        "versionRestore": .bool(restoredOK)
      ])
    }),
    ("Film Lab 2 from its button to Cancel", { [self] in
      let p = try need(), recipe = p.filmLab, two = p.roll.photos.filter { $0.shot != nil }.prefix(2)
      p.filmLab = nil; defer { m.cancelFilmLab(); p.filmLab = recipe; m.path = [.roll(p.roll)] }
      m.path = [.roll(p.roll)]; await pause(0.8); m.edit(p); await until(20) { (GPU.shared?.size(p.id) ?? 0) > 0 }
      await pause(1); let before = p.s /* the step before this one still had settings on their way */, wasDone = p.done
      let t = ms(); m.startFilmLab(Array(two), active: p); await until(60) { !m.plugBusy && p.filmLab?.print != nil }; let e = ms() - t
      guard let q = p.filmLab?.print.flatMap(FilmPrint.init(text:)) else { throw Fail("no film print; " + m.lastError) }
      await shot("11-film")
      for tab in ["Tone", "Color"] { NotificationCenter.default.post(name: .tool, object: tab); await shot("11-" + tab.lowercased()) }
      NotificationCenter.default.post(name: .tool, object: "Film")
      m.greyPick = true; await shot("11-grey"); m.greyPick = false
      m.pickGrey(p, 0.4, 0.2); await until(10) { p.filmLab?.print != q.text }
      let moved = p.filmLab?.print != q.text, used = m.plan(p)?.plain == true
      m.cancelFilmLab(); await pause(0.3)
      let now = p.s, changed = Set(now.keys + before.keys).filter { (now[$0] ?? .null).text != (before[$0] ?? .null).text }.sorted()
      let back = changed.isEmpty && p.done == wasDone && p.filmLab == nil && m.filmLabSession == nil
      return (moved && used && back, ["ms": J(Int(e)), "grey": .bool(moved), "used": .bool(used), "cancelRestores": .bool(back), "changed": .str(changed.joined(separator: " ")), "film": .str(q.film)])
    }),
    ("Darkroom tools: on the screen as in the file, handles, undo", { [self] in
      let p = try need(); guard let g = GPU.shared, let id = p.eid else { throw Fail("no Metal") }
      let port = Viewport.shared, s0 = p.s, rot0 = p.rot, framing0 = p.framing
      defer { m.cancelFilmLab(); p.s = s0; p.rot = rot0; p.framing = framing0; m.engine.prepare([id], s0); port.reset(); m.path = [.roll(p.roll)] }
      m.path = [.roll(p.roll)]; await pause(0.8); m.edit(p); await until(30) { g.size(p.id) > 0 }
      m.startFilmLab([p], active: p); await until(60) { !m.plugBusy && p.filmLab?.print != nil }
      guard let r0 = p.filmLab, var q = r0.print.flatMap(FilmPrint.init(text:)) else { throw Fail("no film print; " + m.lastError) }
      let pic = try await m.engine.small(id)
      let light = UnsafeBufferPointer(start: UnsafeRawPointer(pic.p).assumingMemoryBound(to: Float16.self), count: pic.w * pic.h * 4), step = Float(light.max() ?? 1) / 65535
      let whole = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: light.count); defer { whole.deallocate() }
      for i in 0..<light.count { whole[i] = UInt16(min(65535, max(0, Float(light[i]) / step + 0.5))) }
      /// the small picture through the same C code that writes files, sharpness and grain included
      func file(_ plan: Plan) -> [UInt8] {
        // nr_develop takes the whole numbers of nr_raw_full
        var d = NRDevelop(); d.px = UnsafePointer(whole.baseAddress!); d.w = Int32(pic.w); d.h = Int32(pic.h); d.scale = (step, step, step); d.crop = (0, 0, d.w, d.h); d.W = d.w; d.H = d.h
        let k = Space.sRGB.matrix.map(Float.init); d.curve = Space.sRGB.curve; d.M = (k[0], k[1], k[2], k[3], k[4], k[5], k[6], k[7], k[8]); d.bits = 8; d.stride = 4
        var o = [UInt8](repeating: 0, count: pic.w * pic.h * 4); _ = plan.with { w in o.withUnsafeMutableBytes { nr_develop(&d, w, $0.baseAddress!, nil) } }; return o
      }
      let tests: [(String, String)] = [("curve", "1;curve=0,0,0.25,0.18,0.75,0.84,1,1;red=0,0.02,1,1"), ("mixer", "1;mix=0.4,0.3,0,0,0.5,-0.2,0,0,0,-0.4,0.5,0.2,0,0,0,0.3,0.6,-0.4,0,0,0,0,0,0;vibrance=0.5"), ("lights", "1;vignette=-0.6;light=1,0.4,0.5,0.2,0.3,0.6,1,0.3,0;light=2,0.5,0,0.5,0.6,0.5,-0.8,0,0"), ("mask", "1;clarity=0.7;mask=0.6"), ("detail", "1;sharp=0.8;radius=3;grain=-0.5"), ("even", "1;even=1")]
      var out = Obj(), good = true
      for (name, text) in tests {
        q.tools = PrintTools(text: text); var s = p.s; q.write(to: &s)
        guard let h = p.shot else { throw Fail("no photo") }
        let plan = Plan(h.profile, h.neutral, s, nil); plan.finish = plan.light(pic.p, pic.w, pic.h, [0, 0, 1, 1]); plan.finish?.across = Double(pic.w)
        let d = diff(g.read(pic, plan, pic.w, pic.h), file(plan)), ok = d.0 < 1.0 && q.tools.text == PrintTools(text: q.tools.text).text
        good = good && ok; out[name] = .num((Double(d.0) * 100).rounded() / 100)
      }
      // the tabs, a light with its dots on a turned photo, and one step back for each change
      let first = p.filmLab?.print
      for tab in ["Tone", "Color", "Curve", "Detail", "Local"] { NotificationCenter.default.post(name: .tool, object: tab); await shot("12-" + tab.lowercased()) }
      let model = m
      @MainActor func set(_ text: String) { guard var r = p.filmLab, var x = r.print.flatMap(FilmPrint.init(text:)) else { return }; x.tools = PrintTools(text: text); r.print = x.text; model.updateFilmLab(p, recipe: r) }
      set(tests[2].1); m.lightAt = 0; await shot("12-light"); await pause(0.7)
      set(tests[0].1); NotificationCenter.default.post(name: .tool, object: "Curve"); await shot("12-curve-set"); await pause(0.7)
      let steps = m.past[p.id]?.count ?? 0
      m.undoFilmLab(p); let one = p.filmLab?.print.flatMap(FilmPrint.init(text:))?.tools.lights.count == 2
      m.undoFilmLab(p); let zero = p.filmLab?.print == first
      m.redoFilmLab(p); let again = p.filmLab?.print.flatMap(FilmPrint.init(text:))?.tools.lights.count == 2
      var worst = 0.0
      for r in 0...3 { p.rot = r; p.framing = Framing(angle: 4, stretch: 6); let a = port.place(p), b = port.toPhoto(p, port.toView(p, 0.3, 0.6, a)); let ex: Double = abs(b.x - 0.3), ey: Double = abs(b.y - 0.6); worst = max(worst, max(ex, ey)) }
      GPU.shared?.clipping = true; NotificationCenter.default.post(name: .redraw, object: nil); await shot("12-clipping"); GPU.shared?.clipping = false
      out["steps"] = J(steps); out["undo"] = .bool(one && zero && again); out["handles"] = .num((worst * 1e6).rounded() / 1e6)
      return (good && one && zero && again && worst < 1e-6, out)
    }),
    ("Dust and hairs tapped away, in the preview and the file", { [self] in
      let p = try need(); guard let g = GPU.shared, let id = p.eid, let h = p.shot else { throw Fail("no Metal") }
      let port = Viewport.shared, s0 = p.s, framing0 = p.framing, rot0 = p.rot
      defer { m.cancelFilmLab(); p.s = s0; p.framing = framing0; p.rot = rot0; m.engine.prepare([id], s0); port.reset(); m.path = [.roll(p.roll)] }
      m.path = [.roll(p.roll)]; await pause(0.8); m.edit(p); await until(30) { g.size(p.id) >= 1900 }
      m.startFilmLab([p], active: p); await until(60) { !m.plugBusy && p.filmLab?.print != nil }
      NotificationCenter.default.post(name: .tool, object: "Repair"); await pause(0.8); m.dustTool = .dot; await pause(0.3) // another tab puts the tool away
      // a place on the sensor, on the screen, and back; also turned and straightened
      var worst = 0.0
      for r in 0...3 { for f in [Framing(), Framing(angle: 5, stretch: 8)] {
        p.rot = r; p.framing = f; let a = port.place(p), at = port.toView(p, 0.4, 0.55, a)
        let q = f.mapping(aspect: a.at.width / a.at.height).sample((at.x - a.at.minX) / a.at.width, (at.y - a.at.minY) / a.at.height), t = Viewport.toSensor(q.0, q.1, r)
        worst = max(worst, abs(a.src.minX + t.x * a.src.width - 0.4), abs(a.src.minY + t.y * a.src.height - 0.55))
      } }
      p.rot = rot0; p.framing = framing0
      /// green of every third pixel, both ways
      @MainActor func file() async throws -> [UInt16] {
        m.engine.prepare([id], p.s); let st = try await m.engine.photoState(id), marks = DustMarks.text(st.settings), eng: Engine = m.engine
        let q = fileQuality(st.settings, best: true, clean: false, period: st.info.period)
        return try await eng.raw.run { try eng.withRaw(st.src.file, marks: marks) { r, _ in
          var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]; guard let px = nr_raw_full(r.h, q, &w, &k, &sc) else { throw Fail("full picture") }
          var o: [UInt16] = []; o.reserveCapacity((Int(w) / 3 + 1) * (Int(k) / 3 + 1))
          for y in stride(from: 0, to: Int(k), by: 3) { for x in stride(from: 0, to: Int(w), by: 3) { o.append(px[(y * Int(w) + x) * 4 + 1]) } }
          return o } }
      }
      let plain = try await file()
      m.tapDust(p, CGPoint(x: 0.4, y: 0.55), perPoint: 1.0 / 6000); m.dustTool = .hair
      m.tapDust(p, CGPoint(x: 0.6, y: 0.4), perPoint: 1.0 / 6000); let half = m.hairFrom != nil && DustMarks(p.s).list.count == 1
      m.tapDust(p, CGPoint(x: 0.63, y: 0.43), perPoint: 1.0 / 6000)
      let two = DustMarks.text(p.s), n = DustMarks(p.s).list.count
      let shown = await until(20) { g.marks(p.id) == two }; await shot("11-dust")
      let healed = try await file(), w = h.info.w, c = h.info.crop
      var changed = 0, outside = 0, i = 0
      for y in stride(from: 0, to: h.info.h, by: 3) { for x in stride(from: 0, to: w, by: 3) {
        i += 1; if abs(Int(plain[i - 1]) - Int(healed[i - 1])) < 24 { continue } // evening out the sensor looks at the whole picture, so the last digits move
        let fx = (Double(x) - Double(c[0])) / Double(c[2]), fy = (Double(y) - Double(c[1])) / Double(c[3])
        changed += 1; if !(abs(fx - 0.4) < 0.01 && abs(fy - 0.55) < 0.015) && !(fx > 0.59 && fx < 0.64 && fy > 0.385 && fy < 0.445) { outside += 1 }
      } }
      // zoomed in, the full-size picture has them too; a tap on a ring brings the scan back
      port.zoom(p, CGPoint(x: port.size.width / 2, y: port.size.height / 2), 6); NotificationCenter.default.post(name: .redraw, object: nil)
      let full = await until(30) { g.level(p.id) == 3 && g.marks(p.id) == two }
      m.tapDust(p, CGPoint(x: 0.4, y: 0.55), perPoint: 1.0 / 6000); m.tapDust(p, CGPoint(x: 0.615, y: 0.415), perPoint: 1.0 / 6000)
      let gone = DustMarks(p.s).list.isEmpty, fresh = await until(30) { g.marks(p.id).isEmpty }, same = try await file() == plain
      return (worst < 1e-6 && half && n == 2 && shown && changed > 100 && outside == 0 && full && gone && fresh && same,
        ["place": .num(worst), "marks": J(n), "preview": .bool(shown), "changed": J(changed), "outside": J(outside), "fullSize": .bool(full), "ringBringsBack": .bool(gone && fresh), "scanBackExactly": .bool(same)])
    }),
    ("Settings and other screens", { [self] in m.showSettings = true; await shot("9-settings"); await pause(0.5); m.showSettings = false; await pause(0.8); return (true, [:]) }),
    ("Roll report, no connection, and the permanent address", { [self] in
      guard let r = roll, let one = r.photos.first?.name else { throw Fail("no roll") }
      let names = r.photos.prefix(3).map(\.name), key = "/abcdefghijklmnopqrstuvwxyz"
      let text: Obj = ["version": 2, "headline": .str("336 scans measured, 9 rolls. 12 worth scanning again."), "updatedAt": .num(Date().timeIntervalSince1970 * 1000), "summary": "Text",
        "todo": .arr([.obj(["kind": "moved", "title": "Moved during the scan", "text": "The grain is blurred in one direction. Scan these again with a cable release or the self-timer.", "photos": .arr(names.map { .str($0) })]),
                      .obj(["kind": "soft", "title": "Out of focus", "text": "Softer than the rest of the roll, everywhere in the frame.", "photos": .arr([.str(one)])])]),
        "setup": .arr([.obj(["kind": "parallel", "title": "The right of the camera picture is softer in most scans", "text": "The right keeps about 83% of the fine grain that the left has.", "photos": .arr([])])]),
        "map": .arr([0.97, 1, 0.85, 0.98, 0.99, 0.83, 0.93, 0.95, 0.8].map { .num($0) }),
        "dust": .obj(["spots": 2, "worst": 4.2, "pixels": 0, "w": 6246, "h": 4170, "at": .arr([.arr([1200, 800, 4.2]), .arr([5000, 3300, 1.1])])]),
        "rolls": .arr([.obj(["n": 1, "photos": 36, "first": .str(one), "last": .str(one), "light": 1.2, "grain": 1.06, "sharp": 0.94, "density": 0.8]), .obj(["n": 2, "photos": 1, "first": .str(one), "last": .str(one), "light": .null, "grain": .null, "sharp": .null, "density": .null])])]
      RollReport.keep(r.id, Data(J.obj(text).text.utf8))
      let back = RollReport.kept(r.id), read = back?.todo?.count == 2 && back?.rolls?.count == 2 && back?.rolls?[1].light == nil && back?.dust?.at.count == 2
      m.path = [.roll(r)]; m.current = nil; await pause(0.8)
      NotificationCenter.default.post(name: .tool, object: "report"); await shot("13-report")
      NotificationCenter.default.post(name: .tool, object: "report"); await pause(0.9)
      let temp = "https://a-b.trycloudflare.com" + key, good = "https://box.example.net:10000" + key
      m.lost = Model.explain(URLError(.cannotFindHost), code: 0, server: temp); await shot("13-lost"); m.lost = nil; m.path = []
      let told = Model.explain(URLError(.notConnectedToInternet), code: 0, server: good).hasPrefix("No internet") && Model.explain(nil, code: 404, server: good).contains("key") && Model.explain(nil, code: 0, server: "http://100.1.2.3:8790").contains("Tailscale") && Model.explain(nil, code: 530, server: temp).contains("temporary")
      let address = Model.home(good, for: temp) == good && Model.home(good, for: good) == nil && Model.home(temp, for: good) == nil && Model.home("https://box.example.net/another-key-of-some-length", for: temp) == nil && Model.home("http://box.example.net" + key, for: temp) == nil && Model.home(nil, for: temp) == nil
      // which answers are worth another try
      func answer(_ c: Int, _ path: String = "/k/sync/raw", _ h: [String: String] = [:]) -> HTTPURLResponse { HTTPURLResponse(url: URL(string: "https://x.example" + path)!, statusCode: c, httpVersion: nil, headerFields: h)! }
      let final = SyncClient.problem(answer(404), continued: false) is SyncClient.Refused && !(SyncClient.problem(answer(404, "/fast/x"), continued: false) is SyncClient.Refused), retry = [500, 502, 530, 429].allSatisfy { let e = SyncClient.problem(answer($0), continued: false); return e != nil && !(e is SyncClient.Refused) }
      let part = SyncClient.problem(answer(206), continued: true) == nil && SyncClient.problem(answer(206), continued: false) != nil && SyncClient.whole(answer(206, "/", ["Content-Range": "bytes 4-9/10"]), 10) && !SyncClient.whole(answer(206, "/", ["Content-Range": "bytes 4-9/10"]), 6)
      return (read && told && address && final && retry && part, ["report": .bool(read), "reasons": .bool(told), "address": .bool(address), "refused": .bool(final), "retry": .bool(retry), "secondPart": .bool(part)])
    }),
    ("Work goes on behind other apps", { [self] in m.say("Go to the Home Screen for half a minute, then come back"); Keeper.shared.work("test", true); defer { Keeper.shared.work("test", false) }; let box = Locked((last: ms(), gap: 0.0, stop: false)); Thread.detachNewThread { while true { let s = box.use { b -> Bool in let n = ms(); b.gap = max(b.gap, n - b.last); b.last = n; return b.stop }; if s { return }; usleep(200_000) } }; var left = 0.0, back = 0.0; let N = NotificationCenter.default, a = N.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in left = ms() }, c = N.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in back = ms() }; defer { N.removeObserver(a); N.removeObserver(c) }; state["wait"] = "background"; save(); defer { box.use { $0.stop = true }; state["wait"] = nil }; guard await until(75, { left > 0 }) else { return (nil, ["note": "the app was not left"]) }; await until(180) { back > left }; let away = (back - left) / 1000, gap = box.use { $0.gap } / 1000; return (gap >= 5 ? false : away > 15 ? true : nil, ["secondsAway": round1(away), "longestPause": round1(gap)]) }),
    ("Which way is up, sub-rolls and edit marks", { [self] in
      let p = try need(); guard let h = p.shot, let pic = h.thumb else { throw Fail("no small picture") }; guard Upright.shared.works else { throw Fail("orient.bin is missing in the app") }
      let one = render(pic, Plan(h.profile, h.neutral, FULL, nil), [0, 0, 1, 1], size: nil, space: .sRGB, stride: 4)
      // the same picture turned four ways must get four answers that differ by exactly those turns
      func turned(_ q: Pixels) -> Pixels { let a = [UInt8](q.a), w = q.w, h = q.h; var o = [UInt8](repeating: 255, count: a.count); for y in 0..<h { for x in 0..<w { let from = (y * w + x) * 4, to = (x * h + h - 1 - y) * 4; for c in 0..<4 { o[to + c] = a[from + c] } } }; return Pixels(w: h, h: w, a: Data(o)) }
      var q = one, best = [Int](), t = ms(), sure = [Double](); for _ in 0..<4 { guard let l = Upright.shared.look(q), let i = l.indices.max(by: { l[$0] < l[$1] }) else { throw Fail("no answer") }; best.append(i); sure.append(Double(exp(l[i]))); q = turned(q) }; t = (ms() - t) / 4
      let turns = (0..<4).allSatisfy { best[$0] == (best[0] + 4 - $0) % 4 }
      // two rolls that differ only a little in the colour of the film edge, with one bad edge
      var scans = [NFScan](repeating: NFScan(), count: 48); for i in 0..<48 { let film: Double = i < 26 ? 0.05 : 0.062, wobble: Double = i % 3 == 0 ? 0.001 : 0, bad: Double = i == 9 ? 0.05 : 0; let r = Float(pow(10.0, film + wobble + bad)); scans[i].edge.has.0 = 1; scans[i].edge.side.0 = (r, 1, 0.33) }
      var roll = [Int32](repeating: 0, count: 48); let rolls = nf_rolls(scans, nil, 48, &roll), cut = roll.firstIndex(of: 1) ?? -1
      var s = FULL; let plain = no_touched(J.obj(s).lua, 0, 0); s["Exposure2012"] = .num(0.5); let bright = no_touched(J.obj(s).lua, 0, 0)
      return (turns && rolls == 2 && cut == 26 && plain == 0 && bright & 1 == 1, ["turns": .str("\(best)"), "sure": .str(sure.map { String(format: "%.2f", $0) }.joined(separator: " ")), "msEach": .num(t), "rolls": .num(Double(rolls)), "secondStarts": .num(Double(cut)), "marks": .str("\(plain) \(bright)")]) }),
    ("Deleting frees the space", { [self] in if let r = roll { m.delete(r) }; await pause(0.5); let F = FileManager.default; return (!F.fileExists(atPath: Model.dir("d/raw/selftest")) && !F.fileExists(atPath: Model.dir("d/s/selftest.json")) && roll == nil, ["error": .str(m.lastError)]) })]
  private func checkExports(_ p: Photo) async throws -> (Bool, Obj) {
    guard let id = p.eid else { throw Fail("Photo not loaded") }
    let preview = try await m.engine.previewRGBA(id, size: nil)
    guard let cg = UIImage(pixels: preview)?.cgImage else { throw Fail("Missing reference preview") }
    let ref = bytes(cg)
    var results: Obj = [:], good = true
    // Check cold and warm JPEG encodes separately. The first one can fail
    // independently. Also decode the lossless JXL instead of only timing it.
    var cases = Format.available.filter { $0 != .dng }.flatMap { f in
      f.depths.map { (f, $0, f.ext + String($0)) }
    }
    cases.append((.jxl, 16, "jxlLossless"))
    cases.append((.jpeg, 8, "jpgRepeat"))
    for (format, depth, key) in cases {
      var options = ExportOptions()
      options.format = format
      options.depth[format.rawValue] = depth
      options.lossless = key == "jxlLossless"
      options.long = 1200
      options.sharpen = 0
      let start = ms()
      let file = try await m.write(p, options, number: 1)
      let elapsed = Int(ms() - start)
      let data = try Data(contentsOf: file)
      let (image, description) = read(data)
      if sim {
        let name = key == format.ext + String(depth) ? "sample\(depth)" : key
        try? data.write(to: URL(fileURLWithPath: dir + "/" + name + "." + format.ext))
      }
      let delta = image.map { diff(bytes(upright($0, p)), ref).0 }
      let expected = options.size(p)
      let sizeOK = image.map { abs($0.width - expected.0) <= 1 && abs($0.height - expected.1) <= 1 } ?? false
      if !sizeOK || (delta ?? 99) >= 5 { good = false }
      let difference = delta.map { " diff \(($0 * 10).rounded() / 10)" } ?? ""
      results[key] = .str("\(elapsed)ms \(data.count >> 10)KB " + (description ?? "unreadable") + difference)
    }
    return (good, results)
  }
  private func read(_ d: Data) -> (CGImage?, String?) { guard let s = CGImageSourceCreateWithData(d as CFData, nil), let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return (nil, nil) }; return (i, "\(i.width)x\(i.height) \(i.bitsPerComponent) bit") }
  /// turn a finished picture back to how the camera saw it, to compare
  private func upright(_ i: CGImage, _ p: Photo) -> CGImage { let r = p.rot & 3; if r == 0 { return i }; let w = r & 1 == 1 ? i.height : i.width, h = r & 1 == 1 ? i.width : i.height; let u = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { _ in UIImage(cgImage: i, scale: 1, orientation: [.up, .left, .down, .right][r]).draw(in: CGRect(x: 0, y: 0, width: w, height: h)) }; return u.cgImage ?? i } }
struct SelfTestPill: View { @State private var t = SelfTest.shared
  var body: some View { @Bindable var t = t; if !t.hide { Button { t.open = true } label: { HStack(spacing: 10) { if t.done { Image(systemName: t.rows.contains { $0.ok == false } ? "xmark.circle.fill" : "checkmark.circle.fill").foregroundStyle(.film); Text("\(t.rows.filter { $0.ok == true }.count) of \(t.rows.count) passed") } else { ProgressView().controlSize(.small); Text("\(t.rows.count + 1)/\(t.total) \(t.now)").lineLimit(1) } }.font(.footnote.weight(.medium)).padding(.horizontal, 16).padding(.vertical, 10).glass() }.buttonStyle(.plain).padding(.bottom, 60).sheet(isPresented: $t.open) { NavigationStack { List {
      if t.stopped {
        Text(t.rows.last?.info["error"]?.string ?? "The samples could not be opened. Check the mini PC address.")
        Button("Retry Benchmark") { t.retry() }.disabled(t.running)
      }
      if t.done {
        if t.sent { Label("Report sent", systemImage: "checkmark.circle") }
        else { Button("Send Report Again") { Task { await t.sendProgress() } } }
      }
      ForEach(t.rows) { r in VStack(alignment: .leading, spacing: 3) { HStack { Image(systemName: r.ok == nil ? "minus.circle" : r.ok! ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(r.ok == nil ? .secondary : r.ok! ? Color.green : .red); Text("\(r.id). \(r.step)"); Spacer(); Text(String(format: "%.1f s", r.took / 1000)).foregroundStyle(.secondary).monospacedDigit() }.font(.subheadline); Text(r.info.keys.map { k in k + " " + (r.info[k]!.string ?? r.info[k]!.text) }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary) } } }.navigationTitle("Self-Test").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { t.open = false } } } } } } } }
#if SANITIZED
var deliberateRace = 0
#endif
