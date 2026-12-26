import SwiftUI
struct SettingsView: View { @Environment(Model.self) private var m; @Environment(\.dismiss) private var dismiss; @State private var address = ""; @State private var used = "…"; @State private var sent: Bool?
  @State private var confirmAll = false
  @AppStorage("editor.strip") private var strip = true
  @AppStorage("editor.largeThumbs") private var large = true
  @AppStorage("editor.grid") private var grid = CropGrid.thirds
  var body: some View { @Bindable var m = m
    NavigationStack { Form {
      Section {
        Picker("Engine", selection: $m.engineMode) {
          ForEach(ConversionEngine.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        if m.engineMode == .plugin && !m.pluginReady {
          Text("Connect your Mini PC below once to sync Negative Lab Pro, or switch to Built-in Film Lab.")
            .font(.caption).foregroundStyle(.secondary)
        }
      } header: { Text("Conversion Engine") } footer: { Text("Built-in Film Lab runs clean-room optical density film physics natively at 120 Hz with no limits and no Mini PC required. Switch anytime to use your official Negative Lab Pro plug-in.") }
      Section("Editor") {
        Toggle("Show filmstrip", isOn: $strip)
        Toggle("Large thumbnails in wide windows", isOn: $large).disabled(!strip)
        Picker("Crop grid", selection: $grid) { ForEach(CropGrid.allCases) { Text($0.rawValue).tag($0) } }
      }
      Section {
        Toggle("100% Local Offline Mode", isOn: $m.offlineMode)
        LabeledContent("Plug-in", value: nr_net_cached("/bundle") != 0 ? "On device" : "Not synced")
        LabeledContent("Camera Profiles", value: m.dcpCount > 0 ? "\(m.dcpCount) profiles cached" : (Engine.hasPack ? "Ready on device" : "On demand"))
        if m.looksTotal > 0 { LabeledContent("Film Looks", value: "\(m.looksCached) / \(m.looksTotal) on device") }
        Button { m.stock() } label: {
          HStack { Label("Sync Full Offline Pack", systemImage: "arrow.down.circle"); Spacer(); if m.syncingOffline { ProgressView().controlSize(.small) } }
        }.disabled(m.phase != .ready || m.offlineMode || m.syncingOffline)
      } header: { Text("On-Device Localisation") } footer: { Text("The offline pack includes 1,130 profiles. Four-channel camera profiles are unsupported. Sync before going offline.") }
      Section {
        TextField("https://host:10000/token", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done).onSubmit(save)
        if address != m.server { Button("Save Address", action: save) }
        Button { m.syncNow(verbose: true) } label: {
          HStack {
            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
            Spacer()
            if m.syncingRolls { ProgressView().controlSize(.small) }
            else if let d = m.lastSync { Text(d, style: .time).font(.caption).foregroundStyle(.secondary) }
          }
        }.disabled(Model.testing || m.server.isEmpty || m.offlineMode || m.syncingRolls)
        if let issue = m.syncIssue { Text(issue).foregroundStyle(.orange) }
        if m.fetchingAll {
          Text(m.downloadStatus)
          Button("Pause Downloads") { m.pauseAllDownloads() }
        } else if !Model.testing {
          Button("Download All Originals") { confirmAll = true }
            .disabled(m.server.isEmpty || m.offlineMode || m.syncingRolls || !m.downloadingRolls.isEmpty)
            .confirmationDialog("Download all missing RAW files?", isPresented: $confirmAll, titleVisibility: .visible) {
              Button("Download Originals") { m.syncNow(verbose: true, originals: true) }
            } message: { Text("Large libraries can use many gigabytes. Downloads continue in the background on Wi-Fi, and you can pause and resume without downloading completed files again.") }
        }
      } header: { Text("Mini PC Sync Server") } footer: {
        Text(Model.testing ? "The benchmark uses a separate sample roll." : "Syncing happens by itself: rolls, edits, versions, presets and export settings are the same on every device with this address. Originals are fetched when you open a roll; very large rolls ask first.")
      }
      Section { Button { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { m.managing = true; m.engine.call("LR.manager()") } } label: { Label("Licence and Plug-in Settings", systemImage: "key") }.disabled(!m.pluginReady); if case .failed(let t) = m.phase { Text(t).foregroundStyle(.secondary); Button("Try Again") { m.start() } } } header: { Text("Negative Lab Pro") }
      Section { LabeledContent("Photos and edits", value: used) } header: { Text("Storage") } footer: { Text("Raw photos are copied into the app so rolls open at once. Deleting a roll frees its space.") }
      Section("Help") { Button { Task { sent = await m.report() } } label: { HStack { Label("Send Report to the Mini PC", systemImage: "ladybug"); Spacer(); if let s = sent { Image(systemName: s ? "checkmark" : "xmark").foregroundStyle(.secondary) } } }.disabled(m.engine == nil || m.offlineMode); NavigationLink { Licences() } label: { Label("Acknowledgements", systemImage: "doc.text") } }
      Section {} footer: { Text("Negatives \(Model.version)\nGPU-accelerated Metal pipeline. Previews and exports are close to Lightroom, not identical. A DNG opened in Lightroom is developed by Lightroom itself.").frame(maxWidth: .infinity, alignment: .center).multilineTextAlignment(.center) } }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } } }.toasts()
      .task { address = m.server; m.refreshOfflineStatus(); let n = await Task.detached { () -> Int64 in var t: Int64 = 0; if let e = FileManager.default.enumerator(at: URL(fileURLWithPath: Model.dir("d")), includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) { while let u = e.nextObject() as? URL { t += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) } }; return t }.value; used = ByteCountFormatter.string(fromByteCount: n, countStyle: .file) } }
  private func save() { if m.setServer(address) { address = m.server } else { m.say("That does not look like an address. Example: https://host:10000/token or http://100.1.2.3:8790") } } }
struct Licences: View { private let files = ((try? FileManager.default.contentsOfDirectory(at: Bundle.main.bundleURL.appendingPathComponent("licenses"), includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
  var body: some View { List(files, id: \.self) { f in NavigationLink(f.deletingPathExtension().lastPathComponent) { ScrollView { Text((try? String(contentsOf: f, encoding: .utf8)) ?? "").font(.caption.monospaced()).padding().textSelection(.enabled) }.navigationTitle(f.deletingPathExtension().lastPathComponent) } }.navigationTitle("Acknowledgements").navigationBarTitleDisplayMode(.inline) } }
