import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
final class AppDelegate: NSObject, UIApplicationDelegate {
  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
    BackgroundTransfer.shared.handleSystemEvents(identifier: identifier, completionHandler: completionHandler)
  }
}
@main struct NegativesApp: App { @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate; @Environment(\.scenePhase) private var phase; @State private var m = Model.shared
  init() { UIScrollView.appearance().keyboardDismissMode = .interactive; DispatchQueue.global(qos: .utility).async { _ = GPUPipeline.shared } }
  var body: some Scene { WindowGroup { RootView().environment(m).tint(.film).preferredColorScheme(.dark).task { if Model.testing { SelfTest.shared.begin() } else { m.start() } }
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in GPU.shared?.trim(); m.engine?.relieveMemoryPressure() } }
    .onChange(of: phase) { _, p in
      if p == .active {
        m.handleForeground()
        if m.current != nil { NotificationCenter.default.post(name: .redraw, object: nil) }
        if m.phase == .ready { m.syncNow(); m.startLiveSync() }
      }
      if p == .background {
        m.isBackground = true
        m.stopLiveSync()
        GPU.shared?.trim()
        let t = UIApplication.shared.beginBackgroundTask()
        Task { @MainActor in await m.flush(); UIApplication.shared.endBackgroundTask(t) }
      }
    } } }
extension Color { /// the orange of a film border
  static let film = Color(red: 1, green: 0.62, blue: 0.27), card = Color(white: 0.11) }
extension ShapeStyle where Self == Color { static var film: Color { Color.film } }
extension View { @ViewBuilder func glass(_ s: some Shape = Capsule()) -> some View {
#if compiler(>=6.2)
    if #available(iOS 26, *) { glassEffect(.regular, in: s) } else { background(.ultraThinMaterial, in: s) }
#else
    background(.ultraThinMaterial, in: s)
#endif
  }
  /// messages float above whatever is on the screen
  func toasts() -> some View { modifier(Toasts()) } }
struct Toasts: ViewModifier { @Environment(Model.self) private var m
  func body(content: Content) -> some View { content.overlay(alignment: .top) { if let t = m.toast { Text(t).font(.subheadline.weight(.medium)).multilineTextAlignment(.center).padding(.horizontal, 18).padding(.vertical, 11).glass(RoundedRectangle(cornerRadius: 22)).padding(.horizontal, 20).padding(.top, 6).onTapGesture { m.toast = nil }.transition(.move(edge: .top).combined(with: .opacity)).accessibilityIdentifier("toast") } }.animation(.snappy, value: m.toast) } }
struct RootView: View { @Environment(Model.self) private var m
  var body: some View { @Bindable var m = m
    NavigationStack(path: $m.path) { LibraryView().navigationDestination(for: Route.self) { r in switch r { case .roll(let r): RollView(roll: r); case .editor(let r): EditorView(roll: r) } } }
      /* a touch during the self-test would change its results */ .allowsHitTesting(!Model.testing || SelfTest.shared.done || m.phase != .ready)
      .sheet(isPresented: Binding(get: { !m.sheets.isEmpty }, set: { _ in })) { WindowSheet().environment(m).presentationDetents([.medium, .large]).interactiveDismissDisabled() }
      .sheet(isPresented: Binding(get: { m.choosing != nil && m.sheets.isEmpty }, set: { if !$0, m.sheets.isEmpty { m.choosing = nil } })) { ExportView(photos: m.choosing ?? []).environment(m) }
      .toasts().overlay(alignment: .bottom) { if Model.testing { SelfTestPill() } } } }
extension Model { /// the plug-in's big window is a panel under the photo; every other window is a sheet
  var sheets: [PlugWindow] { windows.filter { !$0.panel || current == nil } }; var panel: PlugWindow? { current == nil ? nil : windows.first { $0.panel } } }
/// The system's own pickers and share sheet
final class Pickers: NSObject, UIDocumentPickerDelegate, PHPickerViewControllerDelegate { static let shared = Pickers(); private var target: Roll?, adding = false
  var top: UIViewController? { let w = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows); var v = (w.first(where: \.isKeyWindow) ?? w.first)?.rootViewController; while let n = v?.presentedViewController, !n.isBeingDismissed { v = n }; return v }
  func show(_ v: UIViewController, _ tries: Int = 0) { guard let t = top, !t.isBeingPresented, t.presentedViewController == nil else { if tries < 60 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.show(v, tries + 1) } }; return }; v.popoverPresentationController?.sourceView = t.view; v.popoverPresentationController?.sourceRect = CGRect(x: t.view.bounds.midX, y: t.view.bounds.maxY - 80, width: 1, height: 1); t.present(v, animated: true) }
  func photos(_ r: Roll?) { target = r; var c = PHPickerConfiguration(); c.selectionLimit = 0; c.filter = .images; c.preferredAssetRepresentationMode = .current; c.selection = .ordered; let p = PHPickerViewController(configuration: c); p.delegate = self; show(p) }
  func files(_ r: Roll?) { target = r; adding = true; let p = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true); p.allowsMultipleSelection = true; p.delegate = self; show(p) }
  func save(_ u: [URL]) { adding = false; let p = UIDocumentPickerViewController(forExporting: u, asCopy: true); p.delegate = self; show(p) }
  func share(_ u: [URL]) { show(UIActivityViewController(activityItems: u, applicationActivities: nil)) }
  func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt u: [URL]) { if adding { take(u.map { f in { r in await Task.detached(priority: .userInitiated) { Pickers.put(f, f.lastPathComponent, r, move: true) }.value } }) } else { Model.shared.say(u.count == 1 ? "Saved" : "\(u.count) files saved") } }
  func picker(_ p: PHPickerViewController, didFinishPicking l: [PHPickerResult]) { p.dismiss(animated: true); take(l.map(\.itemProvider).map { v in { r in let t = v.registeredTypeIdentifiers, use = t.first { UTType($0)?.conforms(to: .rawImage) ?? false } ?? t.first { UTType($0)?.conforms(to: .image) ?? false } ?? t.first ?? "public.image"; return await withCheckedContinuation { k in v.loadFileRepresentation(forTypeIdentifier: use) { u, e in k.resume(returning: u.map { Pickers.put($0, $0.lastPathComponent, r, move: false) } ?? (e?.localizedDescription ?? "could not be read")) } } } }) }
  /// copies three files at a time, each photo shows up as soon as it is there
  private func take(_ l: [(Roll) async -> String?]) { guard !l.isEmpty else { return }; let m = Model.shared, r = target ?? m.newRoll(); target = nil; if !m.path.contains(.roll(r)) { m.path = [.roll(r)] }; r.coming += l.count; Keeper.shared.work("import", true)
    Task { @MainActor in var i = 0, bad: [String] = []; await withTaskGroup(of: String?.self) { g in func next() { if i < l.count { let f = l[i]; i += 1; g.addTask { await f(r) } } }; for _ in 0..<3 { next() }; for await e in g { if let e { bad.append(e) }; r.coming -= 1; m.arrived(r, last: i == l.count && r.coming == 0); next() } }; m.arrived(r, last: true); Keeper.shared.work("import", false); if !bad.isEmpty { m.say(bad.count == 1 ? bad[0] : "\(bad.count) files were not added: \(bad[0])") } } }
  /// nil when it worked
  nonisolated static func put(_ f: URL, _ name: String, _ r: Roll, move: Bool) -> String? { let F = FileManager.default, dir = Model.dir("d/raw/" + r.id), open = f.startAccessingSecurityScopedResource(); defer { if open { f.stopAccessingSecurityScopedResource() } }; do { try F.createDirectory(atPath: dir, withIntermediateDirectories: true); let size = { (p: String) in ((try? F.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? -1 }; var n = name.replacingOccurrences(of: ":", with: "-"), k = 2; while n.hasPrefix(".") { n.removeFirst() }; let b = (n as NSString).deletingPathExtension, e = (n as NSString).pathExtension; while F.fileExists(atPath: dir + "/" + n) { if size(dir + "/" + n) == size(f.path) { return name + " is already in this roll" }; n = "\(b)-\(k).\(e)"; k += 1 }
      let t = dir + "/." + UUID().uuidString; if move { do { try F.moveItem(atPath: f.path, toPath: t) } catch { try F.copyItem(atPath: f.path, toPath: t) } } else { try F.copyItem(atPath: f.path, toPath: t) }; try F.moveItem(atPath: t, toPath: dir + "/" + n); return nil } catch { return name + ": " + error.localizedDescription } } }
