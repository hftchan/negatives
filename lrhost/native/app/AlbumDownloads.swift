import SwiftUI
import Network

// This setting is for photos. Small sync messages (such as marks) can still arrive.
final class PhotoNetwork: @unchecked Sendable {
  static let shared = PhotoNetwork()
  private let monitor = NWPathMonitor(), wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
  private let wifi = Locked(false)
  // With Tailscale on, the usual path can be the tunnel and name no Wi-Fi. So Wi-Fi is asked for by itself,
  // and mobile data (also Wi-Fi Assist) still rules it out.
  private let seen = Locked((wifi: false, cellular: false))
  static var restricted: Bool { UserDefaults.standard.bool(forKey: "downloads.wifiOnly") }
  private let pretended = Locked(nil as Bool?)
  var allowed: Bool { !Self.restricted || pretended.use { $0 } ?? wifi.use { $0 } }
  /// for the self-test: act as if there is, or is no, Wi-Fi
  func pretend(_ on: Bool?) { pretended.use { $0 = on } }
  private init() {
    monitor.pathUpdateHandler = { [weak self] path in
      self?.changed { $0.cellular = path.usesInterfaceType(.cellular) }
    }
    wifiMonitor.pathUpdateHandler = { [weak self] path in
      self?.changed { $0.wifi = path.status == .satisfied }
    }
    let queue = DispatchQueue(label: "photo.network")
    monitor.start(queue: queue)
    wifiMonitor.start(queue: queue)
  }
  private func changed(_ note: (inout (wifi: Bool, cellular: Bool)) -> Void) {
      let ready = seen.use { note(&$0); return $0.wifi && !$0.cellular }
      let before = wifi.use { old in defer { old = ready }; return old }
      if ready != before && Self.restricted {
        Task { @MainActor in
          let m = Model.shared
          for r in m.rolls where m.downloadingRolls.contains(r.id) { r.waitingWiFi = !ready }
          guard ready, m.canSync else { return }
          for r in m.rolls where r.opened && !r.gone && !r.ghosts.isEmpty { m.refreshPreviews(r) }
          if m.phase == .ready { m.resumePersistedDownloads() }
        }
      }
  }
}

struct AlbumDownloads: View {
  let roll: Roll
  @Binding var selecting: Bool
  @Binding var drafting: Bool
  @Environment(Model.self) private var m
  @AppStorage("downloads.wifiOnly") private var wifiOnly = false
  var body: some View {
    let active = m.downloadingRolls.contains(roll.id)
    let n = m.missing(roll).count
    let cached = roll.ghosts.filter { roll.previews[$0] != nil }.count
    VStack(spacing: 5) {
      HStack {
        Menu {
          Picker("Photo downloads on this device", selection: $wifiOnly) {
            Text("Wi-Fi only").tag(true)
            Text("Wi-Fi + mobile data").tag(false)
          }.disabled(!m.downloadingRolls.isEmpty || roll.loadingPreviews)
          if !m.downloadingRolls.isEmpty { Text("Pause downloads to change network.") }
          Button("Download thumbnails") { Task { await m.fetchPreviews(roll) } }
            .disabled(!m.canSync || roll.loadingPreviews)
        } label: { Label(wifiOnly ? "Wi-Fi only" : "Wi-Fi + mobile data", systemImage: "chevron.down.circle") }
        Spacer()
        Button(drafting ? "Done drafting" : "Edit previews") {
          drafting.toggle()
          if drafting && cached < roll.ghosts.count { Task { await m.fetchPreviews(roll) } }
        }
      }
      if active {
        let total = max(1, roll.downloadBatchTotal)
        HStack {
          Text(roll.waitingWiFi ? "Waiting for Wi-Fi" : "Originals · \(roll.downloadBatchDone) of \(total)")
          Spacer()
          Button("Pause") { m.pauseDownloads(roll) }
        }
        ProgressView(value: roll.downloadProgress, total: Double(total)).tint(.film)
      } else if n > 0 && !drafting {
        HStack {
          if !roll.heldDownloads.isEmpty {
            Button("Resume") { m.fetchSelected(roll, names: roll.heldDownloads) }
          }
          Button("Choose Photos") { selecting = true }
          Spacer()
          let size = ByteCountFormatter.string(fromByteCount: m.missingBytes(roll), countStyle: .file)
          Button("Download All · \(size)") { m.fetchOriginals(roll) }.buttonStyle(.bordered)
        }.disabled(!m.canSync)
      }
      if roll.loadingPreviews {
        ProgressView("Thumbnails · \(cached) of \(roll.ghosts.count)", value: Double(cached), total: Double(max(1, roll.ghosts.count)))
      } else if drafting {
        Text("Tap a thumbnail to draft without downloading the RAW.").foregroundStyle(.secondary)
      } else if !m.canSync { Text("Turn off Offline Mode to download photos.") }
      else if roll.previewNotice != "" { Text(roll.previewNotice).foregroundStyle(.secondary) }
    }.font(.footnote).padding(.horizontal).padding(.vertical, 6).background(.bar)
    .onChange(of: wifiOnly) { _, _ in Task { await m.fetchPreviews(roll) } }
  }
}

struct DraftTarget: Identifiable { let id: String }
struct ThumbnailDraft: Codable {
  var exposure = 0.0, contrast = 0.0, warmth = 0.0, saturation = 0.0
  static func key(_ id: String) -> String { "thumbnailDraft." + id }
  static func read(_ id: String) -> ThumbnailDraft? {
    UserDefaults.standard.data(forKey: key(id)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
  }
  static func forget(_ id: String) { UserDefaults.standard.removeObject(forKey: key(id)) }
  func apply(_ p: inout FilmPrint) {
    p[.exposure] = min(2, max(-2, p[.exposure] + exposure))
    p[.contrast] = min(1, max(-1, p[.contrast] + contrast))
    p[.warmth] = min(1, max(-1, p[.warmth] + warmth))
    if !p.bw { p[.saturation] = min(1, max(-1, p[.saturation] + saturation)) }
  }
}
struct DraftEditor: View {
  let roll: Roll, name: String
  @Environment(Model.self) private var m
  @Environment(\.dismiss) private var dismiss
  @State private var d = ThumbnailDraft()
  private var key: String { roll.id + "/" + name }
  private func save(_ download: Bool) {
    UserDefaults.standard.set(try? JSONEncoder().encode(d), forKey: ThumbnailDraft.key(key))
    if download && roll.ghosts.contains(name) { m.fetchOriginals(roll, first: name) }
    dismiss()
  }
  var body: some View {
    NavigationStack {
      VStack {
        if let data = roll.previews[name], let image = UIImage(data: data) {
          let turns = (roll.saved[name]?.rot ?? 0) - (roll.previewRot[name] ?? 0)
          let direction = [UIImage.Orientation.up, .right, .down, .left][turns & 3]
          let picture = image.cgImage.map { UIImage(cgImage: $0, scale: 1, orientation: direction) } ?? image
          Image(uiImage: picture).resizable().scaledToFit()
            .brightness(d.exposure * 0.18).contrast(1 + d.contrast).saturation(1 + d.saturation)
            .colorMultiply(Color(red: 1 + min(d.warmth, 0) * 0.4, green: 1, blue: 1 - max(d.warmth, 0) * 0.4))
          ScrollView {
            Text("Approximate preview. Saved on this device. In Film Lab 2, choose Use preview draft to review it on the original.").foregroundStyle(.secondary)
            row("Exposure", $d.exposure, 1)
            row("Contrast", $d.contrast, 0.5)
            row("Warmth", $d.warmth, 0.5)
            row("Saturation", $d.saturation, 0.5)
            HStack {
              Button("Reset") { d = ThumbnailDraft() }
              Spacer()
              if roll.ghosts.contains(name) {
                Button("Save & download RAW") { save(true) }.disabled(!m.canSync)
              }
            }.padding(.vertical)
          }.font(.footnote).frame(maxHeight: 290)
        } else {
          ContentUnavailableView("Preview unavailable", systemImage: "photo", description: Text("Connect to the mini PC and download thumbnails."))
          Button("Retry") { Task { await m.fetchPreviews(roll) } }.disabled(!m.canSync || roll.loadingPreviews)
        }
      }.padding().navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) { Button("Save draft") { save(false) }.disabled(roll.previews[name] == nil) }
        }
    }.onAppear { d = ThumbnailDraft.read(key) ?? ThumbnailDraft() }
  }
  private func row(_ label: String, _ value: Binding<Double>, _ limit: Double) -> some View {
    HStack { Text(label).frame(width: 78, alignment: .leading); Slider(value: value, in: -limit...limit, step: 0.01).accessibilityLabel(label)
      Text(String(format: "%+.2f", value.wrappedValue)).monospacedDigit().frame(width: 50) }
  }
}
