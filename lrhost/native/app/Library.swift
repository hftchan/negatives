import SwiftUI
struct AddMenu<L: View>: View { var roll: Roll?; @ViewBuilder let label: () -> L
  var body: some View { Menu { Button("Photo Library", systemImage: "photo.on.rectangle.angled") { Pickers.shared.photos(roll) }; Button("Files", systemImage: "folder") { Pickers.shared.files(roll) } } label: { label() } } }
/// Everything you have scanned. The app opens here; nothing is imported until you tap +.
struct LibraryView: View { @Environment(Model.self) private var m; @State private var renaming: Roll?; @State private var name = ""; @State private var deleting: Roll?
  var body: some View { @Bindable var m = m
    Group { if m.phase == .address, m.rolls.isEmpty { AddressView() } else if m.rolls.isEmpty { ContentUnavailableView { Label("No Rolls Yet", systemImage: "film.stack") } description: { Text("Add the raw photos you took of your negatives. Each import becomes a roll.") } actions: { AddMenu { Label("Add Photos", systemImage: "plus").font(.headline).padding(.horizontal, 8) }.buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black) } } else { list } }
      .navigationTitle("Rolls").toolbar { ToolbarItem(placement: .topBarLeading) { Button("Settings", systemImage: "gearshape") { m.showSettings = true } }; ToolbarItemGroup(placement: .topBarTrailing) { if !Model.testing && !m.server.isEmpty && !m.offlineMode { Button { m.syncNow(verbose: true) } label: { if m.syncingRolls { ProgressView().controlSize(.small) } else { Label("Sync", systemImage: "arrow.triangle.2.circlepath") } }.disabled(m.syncingRolls) }; AddMenu { Label("Add Photos", systemImage: "plus") } } }
      .safeAreaInset(edge: .bottom) {
        VStack(spacing: 6) {
          DownloadBanner(excludingRollId: nil)
          if let issue = m.syncIssue { Text(issue).font(.footnote).foregroundStyle(.orange) }
          StartStatus()
        }
      }
      .sheet(isPresented: $m.showSettings) { SettingsView().environment(m) }
      .alert("Rename Roll", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) { TextField("Name", text: $name); Button("Cancel", role: .cancel) {}; Button("Rename") { if let r = renaming { m.rename(r, name) } } }
      .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) { Button("Delete Roll", role: .destructive) { if let r = deleting { withAnimation { m.deleteEverywhere(r) } } }; if let r = deleting, !r.photos.isEmpty, !r.cloud.isEmpty { Button("Remove Downloads Only") { withAnimation { m.removeDownloads(r) } } } } message: { Text(DeleteText.of(m)) } }
  private var list: some View { ScrollView { LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 16)], spacing: 22) { ForEach(m.rolls) { r in NavigationLink(value: Route.roll(r)) { RollCard(roll: r) }.buttonStyle(.plain).contextMenu { Button("Rename", systemImage: "pencil") { name = r.name; renaming = r }; Button("Export…", systemImage: "square.and.arrow.up") { m.open(r); m.choosing = r.photos }; Divider(); Button("Delete", systemImage: "trash", role: .destructive) { deleting = r } } } }.padding(.horizontal, 16).padding(.top, 8) } } }
struct RollCard: View { let roll: Roll
  var body: some View { VStack(alignment: .leading, spacing: 8) { Color.card.aspectRatio(1, contentMode: .fit).overlay { mosaic }.clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous)).overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.08)) }.overlay(alignment: .bottomTrailing) { if roll.coming > 0 { ProgressView().controlSize(.small).padding(8).glass(Circle()).padding(8) } }
      VStack(alignment: .leading, spacing: 2) { Text(roll.name).font(.headline).lineLimit(1); Text(sub).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }.padding(.horizontal, 4) } .accessibilityElement(children: .combine) }
  private var sub: String {
    let n = roll.totalCount
    if roll.photos.isEmpty && !roll.ghosts.isEmpty { return "\(n) photo\(n == 1 ? "" : "s") · on the mini PC" }
    if !roll.ghosts.isEmpty { return "\(roll.photos.count) of \(n) on this device" }
    return "\(n) photo" + (n == 1 ? "" : "s") + (roll.films.count > 1 ? " · \(roll.films.count) films" : "") + (roll.done == 0 ? "" : roll.done == n ? " · all converted" : " · \(roll.done) converted")
  }
  @ViewBuilder private var mosaic: some View { let p = Array(roll.photos.prefix(4)), n = min(4, roll.totalCount); if n == 4 { VStack(spacing: 2) { ForEach(0..<2, id: \.self) { y in HStack(spacing: 2) { ForEach(0..<2, id: \.self) { x in tile(p, 2 * y + x) } } } } } else if n > 0 { tile(p, 0) } else { Image(systemName: "film").font(.largeTitle).foregroundStyle(.tertiary) } } }
extension RollCard {
  @ViewBuilder fileprivate func tile(_ p: [Photo], _ i: Int) -> some View {
    if i < p.count { Thumb(photo: p[i]) } else if i - p.count < roll.ghosts.count { GhostThumb(roll: roll, name: roll.ghosts[i - p.count]) } else { Color.card }
  }
}
/// A photo whose original is still on the mini PC: rough-positive contact-sheet preview
struct GhostThumb: View { let roll: Roll, name: String; var mark = Mark.none; var badge = false; var selected: Bool? = nil
  var body: some View {
    Color.card.overlay {
      if let d = roll.previews[name], let im = UIImage(data: d) {
        Image(uiImage: im).resizable().interpolation(.high).scaledToFill().rotationEffect(.degrees(Double((roll.saved[name]?.rot ?? 0) - (roll.previewRot[name] ?? 0) + roll.turns * 0) * 90))
      } else { Image(systemName: "photo").foregroundStyle(.tertiary) }
    }.clipped().overlay {
      if selected == true { Color.black.opacity(0.35) }
    }.overlay(alignment: .bottomLeading) { MarkBadge(mark: mark) }.overlay(alignment: .bottomTrailing) {
      if let on = selected {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
          .symbolRenderingMode(.palette)
          .foregroundStyle(on ? .black : .white, on ? .film : .clear)
          .font(.title3).shadow(radius: 2).padding(6)
      } else if badge {
        Group {
          if roll.waiting.contains(name) { ProgressView().controlSize(.mini) }
          else { Image(systemName: roll.cloud.contains(name) ? "icloud.and.arrow.down" : "clock").font(.caption2.weight(.semibold)) }
        }.padding(5).background(.black.opacity(0.55), in: Circle()).padding(5)
      }
    }
  }
}
/// Persistent banner showing active background downloads even after navigating away from a roll.
struct DownloadBanner: View { @Environment(Model.self) private var m; var excludingRollId: String?
  private var active: [Roll] { m.rolls.filter { m.downloadingRolls.contains($0.id) && $0.id != excludingRollId } }
  var body: some View {
    if let r = active.first {
      let total = max(1, r.downloadBatchTotal > 0 ? r.downloadBatchTotal : r.totalCount)
      let done = r.downloadBatchTotal > 0 ? min(r.downloadBatchDone, total) : r.photos.count
      HStack(spacing: 12) {
        ProgressView().controlSize(.small)
        VStack(alignment: .leading, spacing: 3) {
          Text(active.count == 1 ? "Downloading \(r.name)" : "Downloading \(active.count) rolls").font(.subheadline.weight(.semibold)).lineLimit(1)
          ProgressView(value: Double(done), total: Double(total)).tint(.film)
          Text("\(done) of \(total) · keeps downloading in background").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        Button("Pause") { m.pauseAllDownloads() }.buttonStyle(.bordered).controlSize(.small)
      }
      .padding(.horizontal, 14).padding(.vertical, 10)
      .glass(RoundedRectangle(cornerRadius: 18))
      .padding(.horizontal, 14)
    }
  }
}
struct Thumb: View { let photo: Photo; var fit = false
  var body: some View { Color.card.overlay { if let t = photo.thumb { Image(uiImage: t).resizable().interpolation(.medium).aspectRatio(contentMode: fit ? .fit : .fill) } else if photo.failed != nil { Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary) } else { ProgressView().controlSize(.small) } }.clipped() } }
struct StartStatus: View { @Environment(Model.self) private var m
  var body: some View { Group { switch m.phase { case .starting: HStack(spacing: 10) { ProgressView().controlSize(.small); Text(m.engineMode == .builtin ? "Starting Film Lab…" : "Starting Negative Lab Pro…").font(.subheadline) }.padding(.horizontal, 18).padding(.vertical, 11).glass()
      case .failed(let t): HStack(spacing: 14) { Text(t).font(.subheadline); Button("Try Again") { m.start() }.font(.subheadline.bold()) }.padding(.horizontal, 18).padding(.vertical, 12).glass(RoundedRectangle(cornerRadius: 22)).padding(.horizontal)
      case .address where !m.rolls.isEmpty: Button("Set the mini PC address to start Negative Lab Pro") { m.showSettings = true }.font(.subheadline.bold()).padding(.horizontal, 18).padding(.vertical, 12).glass(); default: EmptyView() } }.padding(.bottom, 8).animation(.snappy, value: m.phase) } }
/// asked once, and only when the app was built without an address
struct AddressView: View { @Environment(Model.self) private var m; @State private var a = ""; @State private var bad = false; @FocusState private var on: Bool
  var body: some View { VStack(spacing: 18) { Image(systemName: "externaldrive.connected.to.line.below").font(.system(size: 44)).foregroundStyle(.film); Text("Connect Your Mini PC").font(.title2.bold()); Text("Negative Lab Pro is fetched from it once. After that the app works without it.").multilineTextAlignment(.center).foregroundStyle(.secondary)
      TextField("https://host:10000/token", text: $a).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().focused($on).submitLabel(.go).onSubmit(go).padding(14).background(Color.card, in: RoundedRectangle(cornerRadius: 14)); if bad { Text("That does not look like an address. Example: https://host:10000/token or http://100.1.2.3:8790").font(.footnote).foregroundStyle(.red) }
      Button(action: go) { Text("Connect").font(.headline).frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black).disabled(a.isEmpty)
      if !Model.testing {
      Divider().padding(.vertical, 4)
      Button { m.useBuiltInEngine() } label: { Label("Use Built-in Film Lab", systemImage: "film.stack").font(.headline).frame(maxWidth: .infinity) }.buttonStyle(.bordered).controlSize(.large)
      Text("Convert C-41 and B&W negatives natively on-device with no Mini PC or plug-in required.").font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
    } }.padding(28).frame(maxWidth: 460) }
  private func go() { bad = !m.setServer(a); if !bad { on = false } } }
/// The photos of one roll
struct RollView: View { let roll: Roll; @Environment(Model.self) private var m; @Environment(\.dismiss) private var dismiss; @State private var selecting = false; @State private var picked = Set<Photo>(); @State private var pickedGhosts = Set<String>(); @State private var renaming = false; @State private var name = ""; @State private var deleting = false; @State private var show = GridFilter.all; @State private var naming: FilmPart?
  private let columns = [GridItem(.adaptive(minimum: 112), spacing: 3)]; private var chosen: [Photo] { selecting ? roll.photos.filter(picked.contains) : roll.photos }
  private var downloadableGhosts: [String] { roll.ghosts.filter(roll.cloud.contains) }
  private var totalSelected: Int { picked.count + pickedGhosts.count }
  private var allSelectableCount: Int { roll.photos.count + downloadableGhosts.count }
  var body: some View { ScrollView { LazyVGrid(columns: columns, spacing: 3) { ForEach(roll.films) { f in let l = shown(f.names)
        if !l.isEmpty { Section { ForEach(l, id: \.self) { n in if let p = roll.here[n] { cell(p) } else { ghost(n) } } } header: { if roll.films.count > 1 || f.named { filmHeader(f) } } } } }.padding(.bottom, 12)
      if show != .all, roll.films.allSatisfy({ shown($0.names).isEmpty }) { ContentUnavailableView(show == .edited ? "No Edited Photos" : "Every Photo Is Edited", systemImage: "slider.horizontal.3").padding(.vertical, 40) }
      if m.downloadingRolls.contains(roll.id) {
        let total = max(1, roll.downloadBatchTotal > 0 ? roll.downloadBatchTotal : roll.totalCount)
        let done = roll.downloadBatchTotal > 0 ? min(roll.downloadBatchDone, total) : roll.photos.count
        VStack(spacing: 10) {
          ProgressView("Downloading originals · \(done) of \(total)", value: Double(done), total: Double(total))
          Text("Downloads continue in the background if you leave this screen or app.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
          Button("Pause") { m.pauseDownloads(roll) }.buttonStyle(.bordered)
        }.font(.footnote).padding(.horizontal, 24).padding(.bottom, 8)
      } else if !roll.ghosts.isEmpty {
        VStack(spacing: 8) {
          let n = m.missing(roll).count
          if n > 0 {
            HStack(spacing: 10) {
              Button { selecting = true } label: {
                Label("Choose Photos", systemImage: "checkmark.circle")
              }.buttonStyle(.bordered).disabled(!m.canSync)
              Button { roll.paused = false; m.fetchOriginals(roll) } label: {
                Label("All \(n) · \(ByteCountFormatter.string(fromByteCount: m.missingBytes(roll), countStyle: .file))", systemImage: "arrow.down.circle")
              }.buttonStyle(.bordered).foregroundStyle(.film).disabled(!m.canSync)
            }
            Text(m.canSync ? "Rough-positive previews. Tap a photo to download & open it, or Choose Photos to pick specific frames." : "Turn off Offline Mode to download.")
          } else { Text("These photos are still on their way from your other device.") }
        }.font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24).padding(.bottom, 8)
      }
      Text(footer).font(.footnote).foregroundStyle(.secondary).padding(.bottom, 24) }
      .navigationTitle(selecting ? (totalSelected == 0 ? "Select Photos" : "\(totalSelected) Selected") : roll.name).navigationBarTitleDisplayMode(.inline).navigationBarBackButtonHidden(selecting)
      .toolbar { if selecting { ToolbarItem(placement: .topBarLeading) { Button(totalSelected == allSelectableCount && allSelectableCount > 0 ? "None" : "All") { if totalSelected == allSelectableCount { picked = []; pickedGhosts = [] } else { picked = Set(roll.photos); pickedGhosts = Set(downloadableGhosts) } } }; ToolbarItem(placement: .topBarTrailing) { Button("Done") { leave() }.bold() } } else { ToolbarItemGroup(placement: .topBarTrailing) { AddMenu(roll: roll) { Label("Add Photos", systemImage: "plus") }; Menu { Button("Select", systemImage: "checkmark.circle") { selecting = true }; Button("Rename", systemImage: "pencil") { name = roll.name; renaming = true }; Button("Rotate All", systemImage: "rotate.right") { m.rotate(roll.photos) }; Button("Turn All Upright", systemImage: "wand.and.rays") { m.autoRotate(roll.photos) }.disabled(roll.photos.isEmpty); Picker("Show", selection: $show) { ForEach(GridFilter.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline); Menu("Analyse Roll", systemImage: "waveform.badge.magnifyingglass") { Button("Sensor Dust and Exposure", systemImage: "cpu") { m.runRollAnalysis(roll, engine: "native") }; Divider(); Button("Ask Neon", systemImage: "sparkles") { m.runRollAnalysis(roll, engine: "neon") }; Button("Ask Astra", systemImage: "wand.and.stars") { m.runRollAnalysis(roll, engine: "astra") }; Button("Ask Opus", systemImage: "brain") { m.runRollAnalysis(roll, engine: "opus") }; Divider(); Button("Show Result", systemImage: "doc.text.magnifyingglass") { m.showAnalysis(roll) } }.disabled(!m.canSync); Divider(); Button("Delete Roll", systemImage: "trash", role: .destructive) { deleting = true } } label: { Label("More", systemImage: "ellipsis.circle") } } } }
      .alert("Rename Roll", isPresented: $renaming) { TextField("Name", text: $name); Button("Cancel", role: .cancel) {}; Button("Rename") { m.rename(roll, name) } }
      .alert("Name This Film", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) { TextField("Film", text: $name); Button("Cancel", role: .cancel) {}; Button("Save") { if let f = naming { m.nameFilm(roll, f.id, name) } } } message: { Text("For example the film and where you used it.") }
      .confirmationDialog(selecting ? "Delete \(picked.count) photo\(picked.count == 1 ? "" : "s")?" : "Delete “\(roll.name)”?", isPresented: $deleting, titleVisibility: .visible) { Button("Delete", role: .destructive) { withAnimation { if selecting { chosen.forEach(m.remove); leave() } else { m.deleteEverywhere(roll) } } }; if !selecting, !roll.photos.isEmpty, !roll.cloud.isEmpty { Button("Remove Downloads Only") { withAnimation { m.removeDownloads(roll) } } } } message: { Text(DeleteText.of(m)) }
      .safeAreaInset(edge: .bottom) {
        VStack(spacing: 6) {
          DownloadBanner(excludingRollId: roll.id)
          if selecting && !pickedGhosts.isEmpty && picked.isEmpty {
            let names = roll.ghosts.filter(pickedGhosts.contains)
            let size = ByteCountFormatter.string(fromByteCount: m.selectedBytes(roll, names: names), countStyle: .file)
            HStack(spacing: 10) {
              Button {
                leave()
                m.fetchSelected(roll, names: names)
              } label: {
                Label("Download \(names.count) · \(size)", systemImage: "arrow.down.circle.fill").font(.headline).frame(maxWidth: .infinity)
              }.buttonStyle(.borderedProminent).foregroundStyle(m.canSync ? .black : Color.gray).disabled(!m.canSync)
            }.controlSize(.large).lineLimit(1).padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
          } else {
            HStack(spacing: 10) {
              if selecting && !pickedGhosts.isEmpty {
                let names = roll.ghosts.filter(pickedGhosts.contains)
                Button {
                  leave()
                  m.fetchSelected(roll, names: names)
                } label: {
                  Label("Download (\(names.count))", systemImage: "arrow.down.circle").font(.headline)
                }.buttonStyle(.borderedProminent).foregroundStyle(m.canSync ? .black : Color.gray).disabled(!m.canSync)
              }
              Button { let l = chosen; leave(); convert(l) } label: { Label(selecting ? "Convert" : "Convert All", systemImage: "wand.and.stars").font(.headline).frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).foregroundStyle(cannotConvert ? Color.gray : .black).disabled(cannotConvert)
              if selecting {
                Button { m.rotate(chosen) } label: { Image(systemName: "rotate.right").frame(minWidth: 22) }.buttonStyle(.bordered).disabled(picked.isEmpty).accessibilityLabel("Rotate")
                Button(role: .destructive) { deleting = true } label: { Image(systemName: "trash").frame(minWidth: 22) }.buttonStyle(.bordered).disabled(picked.isEmpty).accessibilityLabel("Delete")
              }
              Button { m.choosing = chosen; leave() } label: { Label(selecting ? "Export" : "Export All", systemImage: "square.and.arrow.up").font(.headline).labelStyle(BarLabel(short: selecting)).frame(maxWidth: selecting ? nil : .infinity) }.buttonStyle(.bordered).disabled(chosen.isEmpty || roll.coming > 0).accessibilityLabel("Export")
            }.controlSize(.large).lineLimit(1).padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
          }
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .tool)) { if $0.object as? String == "select" { selecting = true; picked = Set(roll.photos.prefix(3)) } else { leave() } }
      .onAppear { m.current = nil; m.open(roll); m.syncIfOld() }.onChange(of: m.phase) { m.open(roll) } }
  private var footer: String { roll.photos.isEmpty && !roll.ghosts.isEmpty ? "" : roll.coming > 0 ? "Adding \(roll.coming)…" : "\(roll.photos.count) photo\(roll.photos.count == 1 ? "" : "s")" + (roll.done > 0 ? ", \(roll.done) converted" : "") + (untouched > 0 && untouched < roll.films.reduce(0) { $0 + $1.names.count } ? ", \(untouched) not edited" : "") }
  private var untouched: Int { roll.films.reduce(0) { $0 + $1.names.filter { !mark($0).touched }.count } }
  private var cannotConvert: Bool { chosen.isEmpty || m.phase != .ready || roll.coming > 0 || (!selecting && m.downloadingRolls.contains(roll.id)) }
  private func ghost(_ name: String) -> some View {
    let on = pickedGhosts.contains(name)
    return Button {
      if selecting {
        if on { pickedGhosts.remove(name) } else { pickedGhosts.insert(name) }
      } else {
        roll.openNext = name
        m.fetchOriginals(roll, first: name)
      }
    } label: {
      GhostThumb(roll: roll, name: name, mark: mark(name), badge: true, selected: selecting ? on : nil).aspectRatio(1, contentMode: .fit)
    }
      .buttonStyle(.plain).contentShape(Rectangle()).disabled(!roll.cloud.contains(name))
      .accessibilityLabel((name as NSString).deletingPathExtension + ", not downloaded" + MarkBadge.words(mark(name))).accessibilityIdentifier("ghost")
  }
  private func mark(_ n: String) -> Mark { if let p = roll.here[n] { return p.mark }; _ = roll.turns; return m.ghostMark(roll, n) }
  private func shown(_ l: [String]) -> [String] { show == .all ? l : l.filter { mark($0).touched == (show == .edited) } }
  /// the line above each film of the roll
  private func filmHeader(_ f: FilmPart) -> some View { let photos = f.names.compactMap { roll.here[$0] }
    return HStack(alignment: .firstTextBaseline, spacing: 8) { VStack(alignment: .leading, spacing: 1) { Text(f.title).font(.headline); Text(f.detail).font(.footnote).foregroundStyle(.secondary) }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader); Spacer()
      Menu { Button("Name This Film", systemImage: "pencil") { name = f.named ? f.title : ""; naming = f }
        Button("Convert This Film", systemImage: "wand.and.stars") { convert(photos) }.disabled(photos.isEmpty || m.phase != .ready || roll.coming > 0)
        Button("Select These", systemImage: "checkmark.circle") { selecting = true; picked = Set(photos); pickedGhosts = Set(f.names.filter { roll.here[$0] == nil && roll.cloud.contains($0) }) }
        if f.id != roll.films.first?.id { Button("Join With the Film Before", systemImage: "arrow.triangle.merge") { m.joinFilm(roll, f.id) } } } label: { Image(systemName: "ellipsis").frame(width: 44, height: 30).contentShape(Rectangle()) }.accessibilityLabel("Options for " + f.title) }
      .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 6) }
  private func leave() { selecting = false; picked = []; pickedGhosts = [] }
  private func convert(_ l: [Photo]) { guard let f = l.first else { return }; m.edit(f); m.convert(l, active: f) }
  private func cell(_ p: Photo) -> some View { let on = picked.contains(p); return Button { if selecting { if on { picked.remove(p) } else { picked.insert(p) } } else { m.edit(p) } } label: { Thumb(photo: p).aspectRatio(1, contentMode: .fit).overlay { if selecting, on { Color.black.opacity(0.35) } }.overlay(alignment: .bottomTrailing) { if selecting { Image(systemName: on ? "checkmark.circle.fill" : "circle").symbolRenderingMode(.palette).foregroundStyle(on ? .black : .white, on ? .film : .clear).font(.title3).shadow(radius: 2).padding(6) } }.overlay(alignment: .bottomLeading) { MarkBadge(mark: p.mark) } }.buttonStyle(.plain).contentShape(Rectangle()).accessibilityLabel(p.title + MarkBadge.words(p.mark)).accessibilityIdentifier("photo")
      .contextMenu { Button("Convert", systemImage: "wand.and.stars") { convert([p]) }.disabled(p.eid == nil); Button("Rotate", systemImage: "rotate.right") { m.rotate([p]) }; Button("Turn Upright", systemImage: "wand.and.rays") { m.autoRotate([p]) }; if !roll.films.contains(where: { $0.id == p.name }) { Button("A New Film Starts Here", systemImage: "film") { m.startFilm(roll, at: p.name) } }; Button("Export…", systemImage: "square.and.arrow.up") { m.choosing = [p] }.disabled(p.eid == nil); Divider(); Button("Delete", systemImage: "trash", role: .destructive) { withAnimation { m.remove(p) } } } preview: { if let t = p.thumb { Image(uiImage: t).resizable().scaledToFit().frame(width: 320) } } } }
extension Model { func edit(_ p: Photo) { current = p; if path.last != .editor(p.roll) { path.append(.editor(p.roll)) } } }
struct BarLabel: LabelStyle { let short: Bool; @ViewBuilder func makeBody(configuration c: Configuration) -> some View { if short { c.icon } else { HStack(spacing: 7) { c.icon; c.title } } } }
enum DeleteText { static func of(_ m: Model) -> String {
  m.server.isEmpty || Model.testing ? "The photos and edits in this app are removed. The originals in your photo library or Files stay."
    : "Deleting works on all your devices. The mini PC keeps the originals in its trash folder. Removing downloads only frees space on this device." } }
