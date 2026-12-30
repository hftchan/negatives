import SwiftUI

/// What the mini PC measured in the raw files of an album (tools/roll_report.py). Our own measurements; nobody's opinion.
struct RollReport: Decodable {
  struct Item: Decodable { let kind, title, text: String; let photos: [String] }
  struct Film: Decodable { let n, photos: Int; let first, last: String; let light, grain, sharp, density: Double? }
  struct Dust: Decodable { let spots, pixels: Int; let worst, w, h: Double; let at: [[Double]] }
  var headline: String?, updatedAt: Double?, summary: String?, error: String?
  var todo: [Item]?, setup: [Item]?, rolls: [Film]?, map: [Double]?, dust: Dust?
  var running: Bool?, done: Int?, of: Int?
  static func file(_ id: String) -> URL { URL(fileURLWithPath: Model.dir("d/r/" + id + ".json")) }
  static func kept(_ id: String) -> RollReport? { (try? Data(contentsOf: file(id))).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } }
  static func keep(_ id: String, _ d: Data) {
    try? FileManager.default.createDirectory(at: file(id).deletingLastPathComponent(), withIntermediateDirectories: true)
    try? d.write(to: file(id), options: .atomic)
  }
  static func icon(_ kind: String) -> String {
    switch kind {
    case "moved": return "move.3d"
    case "soft": return "camera.metering.unknown"
    case "lean": return "skew"
    case "clipped": return "sun.max.trianglebadge.exclamationmark"
    case "better": return "star"
    case "twins": return "square.on.square"
    case "blank", "thin": return "moon"
    case "unread": return "exclamationmark.triangle"
    case "light", "uneven": return "lightbulb"
    case "iso": return "camera.aperture"
    default: return "viewfinder"
    }
  }
  static func short(_ n: String) -> String { (n as NSString).deletingPathExtension }
}

struct ReportView: View {
  let roll: Roll
  @Environment(Model.self) private var m
  @Environment(\.dismiss) private var dismiss
  @State private var r: RollReport?
  @State private var note = ""
  @State private var now: (done: Int, of: Int)?
  var body: some View {
    NavigationStack {
      List {
        if let now {
          VStack(alignment: .leading, spacing: 6) {
            Text(now.of > 0 ? "Measuring photo \(min(now.done + 1, now.of)) of \(now.of)" : "Waiting for its turn on the mini PC").font(.subheadline)
            if now.of > 0 { ProgressView(value: Double(min(now.done, now.of)), total: Double(now.of)).tint(.film) } else { ProgressView() }
            Text("You can close this. The mini PC goes on by itself.").font(.footnote).foregroundStyle(.secondary)
          }.accessibilityElement(children: .combine)
        }
        if note != "" { Label(note, systemImage: "wifi.exclamationmark").font(.footnote).foregroundStyle(.orange) }
        if let r, let head = r.headline {
          Section { Text(head).font(.headline) } footer: {
            if let t = r.updatedAt { Text("Measured \(Date(timeIntervalSince1970: t / 1000).formatted(date: .abbreviated, time: .shortened))") }
          }
          if let l = r.todo, !l.isEmpty { Section("Photos") { ForEach(l, id: \.kind, content: item) } }
          if let l = r.setup, !l.isEmpty { Section("Your Scanning Set-up") { ForEach(l, id: \.kind, content: item) } }
          if let map = r.map, map.count == 9 { Section { sharpness(map) } header: { Text("Sharpness Across the Camera Picture") } footer: { Text("How much of the finest film grain each part keeps, compared with the sharpest part.") } }
          if let d = r.dust, d.w > 0, d.h > 0 { Section { dust(d) } header: { Text("Dust on the Camera Sensor") } footer: { Text(d.spots == 0 ? "No spot returns in every photo." : "These spots are in the same place in every photo, so they are on the sensor. They are taken out of your photos by themselves. Cleaning the sensor removes them for good.") } }
          if let l = r.rolls, !l.isEmpty { Section { ForEach(l, id: \.n, content: film) } header: { Text("Rolls") } footer: { Text("Light: how many stops more light the scan could take. Grain: compared with the usual roll in this album.") } }
          Section { DisclosureGroup("How This Is Measured") { Text(Self.how).font(.footnote).foregroundStyle(.secondary) } }
        }
      }
      .overlay { if r?.headline == nil && now == nil && note == "" { ProgressView() } }
      .navigationTitle("Roll Report").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if let s = r?.summary, s != "" { ToolbarItem(placement: .topBarLeading) { ShareLink(item: roll.name + "\n\n" + s) } }
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }.task { await load() }
  }
  static let how = "Every number comes from the raw files, measured on your own mini PC. No AI and no outside service.\n\nFocus: film grain covers the whole frame, so it shows whether a scan is sharp even where the photo itself is not. Its finest part is compared with its coarser part, with sensor noise taken off first, in nine places. Each scan is judged against its own roll, because every film has different grain.\n\nMovement: grain that is blurred in one direction only.\n\nExposure: densities above the clear edge of the film.\n\nScanned twice: the patterns of density match, also upside down or shifted."

  @MainActor private func load() async {
    if r == nil { r = await Task.detached { [id = roll.id] in RollReport.kept(id) }.value }
    guard m.canSync, m.syncable(roll.id) else { if r == nil { note = "Turn off Offline Mode and connect to the mini PC to measure this album." }; return }
    var missed = 0
    while !Task.isCancelled {
      let answer = try? await SyncClient.request(path: "/sync/report?id=" + enc(roll.id), timeout: 20)
      if Task.isCancelled { return }
      guard let (code, data) = answer, code == 200 || code == 202 || code == 404 || code == 500, let got = try? JSONDecoder().decode(RollReport.self, from: data) else {
        missed += 1
        if missed > 1 { now = nil; note = answer?.0 == 404 ? "This mini PC does not make reports yet." : "The mini PC can’t be reached. Trying again." + (r == nil ? "" : " This is the last report.") }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        continue
      }
      missed = 0
      note = got.error.map { "The mini PC could not finish the report. " + $0 } ?? ""
      if got.headline != nil { r = got; if got.running != true { RollReport.keep(roll.id, data) } }
      now = got.running == true ? (got.done ?? 0, got.of ?? 0) : nil
      if got.running != true { return }
      try? await Task.sleep(nanoseconds: 2_500_000_000)
    }
  }
  private func open(_ n: String) {
    dismiss()
    if let p = roll.here[n] { m.edit(p) } else if roll.cloud.contains(n) { roll.openNext = n; m.fetchOriginals(roll, first: n) }
  }
  private func item(_ i: RollReport.Item) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Label(i.title, systemImage: RollReport.icon(i.kind)).font(.subheadline.weight(.semibold))
      Text(i.text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if !i.photos.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          LazyHStack(spacing: 6) {
            ForEach(i.photos, id: \.self) { n in
              Button { open(n) } label: {
                VStack(spacing: 3) {
                  Group { if let p = roll.here[n] { Thumb(photo: p) } else { GhostThumb(roll: roll, name: n, badge: true) } }.frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 8))
                  Text(RollReport.short(n)).font(.caption2).foregroundStyle(.secondary)
                }
              }.buttonStyle(.plain).accessibilityLabel(RollReport.short(n)).disabled(roll.here[n] == nil && !roll.cloud.contains(n))
            }
          }
        }.frame(height: 104)
      }
    }.padding(.vertical, 4)
  }
  private func sharpness(_ v: [Double]) -> some View {
    VStack(spacing: 2) {
      ForEach(0..<3, id: \.self) { y in
        HStack(spacing: 2) {
          ForEach(0..<3, id: \.self) { x in
            let k = v[y * 3 + x]
            Text("\(Int((100 * k).rounded()))%").font(.footnote.monospacedDigit()).foregroundStyle(k > 0.7 ? .black : .white)
              .frame(maxWidth: .infinity, minHeight: 44).background(Color.film.opacity(max(0.12, (k - 0.4) / 0.6)))
          }
        }
      }
    }.clipShape(RoundedRectangle(cornerRadius: 8)).frame(maxWidth: 420).frame(maxWidth: .infinity)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(zip(["top left", "top", "top right", "left", "middle", "right", "bottom left", "bottom", "bottom right"], v).map { "\($0) \(Int((100 * $1).rounded())) percent" }.joined(separator: ", "))
  }
  private func dust(_ d: RollReport.Dust) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(d.spots == 0 ? "Clean" : "\(d.spots) spot\(d.spots == 1 ? "" : "s")").font(.subheadline)
      if !d.at.isEmpty {
        SwiftUI.Canvas { c, size in
          for s in d.at where s.count >= 3 {
            let q = 3 + min(6, max(0, s[2])) * 0.8
            c.stroke(Path(ellipseIn: CGRect(x: s[0] / d.w * size.width - q, y: s[1] / d.h * size.height - q, width: 2 * q, height: 2 * q)), with: .color(.film), lineWidth: 1.5)
          }
        }.aspectRatio(d.w / d.h, contentMode: .fit).background(Color.card, in: RoundedRectangle(cornerRadius: 8)).frame(maxWidth: 420).frame(maxWidth: .infinity).accessibilityHidden(true)
      }
    }
  }
  private func film(_ f: RollReport.Film) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) { Text("Roll \(f.n)").font(.subheadline.weight(.semibold)); Spacer(); Text("\(RollReport.short(f.first)) to \(RollReport.short(f.last))").font(.footnote).foregroundStyle(.secondary) }
      Text(facts(f)).font(.footnote).foregroundStyle(.secondary)
    }.accessibilityElement(children: .combine)
  }
  private func facts(_ f: RollReport.Film) -> String {
    var l = ["\(f.photos) photo\(f.photos == 1 ? "" : "s")"]
    if let s = f.sharp { l.append("\(Int((100 * s).rounded()))% sharp") }
    if let v = f.light { l.append(v >= 0.5 ? String(format: "%.1f stops more light", v) : v < 0 ? String(format: "%.1f stops less light", -v) : "light is right") }
    if let g = f.grain { l.append(abs(g - 1) < 0.03 ? "usual grain" : "grain \(Int(abs(100 * g - 100).rounded()))% \(g > 1 ? "coarser" : "finer")") }
    return l.joined(separator: " · ")
  }
}

/// Said where it matters: what you see may be old, why, and what to do.
struct LostBanner: View {
  @Environment(Model.self) private var m
  var body: some View {
    if let t = m.lost, !m.offlineMode {
      VStack(alignment: .leading, spacing: 8) {
        Label { Text(t).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "externaldrive.badge.xmark").foregroundStyle(.orange) }
        HStack {
          Button(m.syncingRolls ? "Trying…" : "Try Again") { m.syncNow(verbose: true) }.disabled(m.syncingRolls)
          Button("Address") { m.path = []; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { m.showSettings = true } }
        }.buttonStyle(.bordered).controlSize(.small)
      }.font(.footnote).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 8).background(.bar).accessibilityIdentifier("lost")
    }
  }
}

// MARK: the address of the mini PC
extension Model {
  private static let homeKey = "server.home"
  static func temporary(_ a: String) -> Bool { URL(string: a)?.host?.hasSuffix(".trycloudflare.com") == true }
  /// The address that never changes, when the mini PC says one. Only over https, and only for the key this device already has.
  static func home(_ said: String?, for server: String) -> String? {
    guard let said, let new = URL(string: said), let old = URL(string: server), new.scheme == "https", new.host != nil, new.user == nil, new.query == nil,
          !temporary(said), new.lastPathComponent.count >= 20, new.lastPathComponent == old.lastPathComponent, said != server else { return nil }
    return said
  }
  /// Why the mini PC did not answer, and what to do about it.
  static func explain(_ e: Error?, code: Int, server: String) -> String {
    let n = e as NSError?
    if n?.domain == NSURLErrorDomain, [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff].contains(n?.code ?? 0) {
      return "No internet connection. Edits are kept here and sent later."
    }
    if temporary(server) { return "This device still has a temporary mini PC address, and that one has stopped working. Rolls, colours and pictures are missing until you put in the permanent address." }
    if [401, 403, 404].contains(code) { return "The mini PC answered, but the key at the end of its address is not right. Copy the whole address again." }
    if server.hasPrefix("http://") { return "The mini PC can’t be reached. Turn on Tailscale, or use the address that starts with https." }
    return "The mini PC can’t be reached, so new rolls, colours and pictures may be missing. Edits are kept here and sent later."
  }
  @MainActor private func adopt(_ a: String) {
    guard nr_net_set(a) != 0 else { return }
    stopLiveSync()
    if phase == .ready { startLiveSync() }
    if downloadingRolls.isEmpty { resumePersistedDownloads() }
  }
  /// After a sync that worked: remember the permanent address, and stop using a temporary one.
  @MainActor func learnHome() async {
    let here = server
    guard here.hasPrefix("https"), let (code, data) = try? await SyncClient.request(path: "/sync/ping", timeout: 15), code == 200, server == here,
          let home = Self.home((try? J(parse: data))?["home"].string, for: here) else { return }
    if !Model.testing { UserDefaults.standard.set(home, forKey: Self.homeKey) }
    if Self.temporary(here), await answers(home), server == here { adopt(home) }
  }
  /// After a sync that failed: true when the permanent address is known, works and is in use from now on.
  @MainActor func tryHome() async -> Bool {
    let here = server
    guard let home = Self.home(UserDefaults.standard.string(forKey: Self.homeKey), for: here), await answers(home), server == here else { return false }
    adopt(home)
    return true
  }
  private func answers(_ a: String) async -> Bool {
    guard !Model.testing, let u = URL(string: a + "/sync/ping") else { return false }
    let r = try? await URLSession.shared.data(for: URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12))
    return (r?.1 as? HTTPURLResponse)?.statusCode == 200 && (r.flatMap { try? J(parse: $0.0) })?["sync"].bool == true
  }
}
