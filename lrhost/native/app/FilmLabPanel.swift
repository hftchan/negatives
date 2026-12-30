// Native SwiftUI control panel for the clean-room Built-in Film Lab engine.
// Runs at 120 Hz directly into Metal GPU curves with zero Lua overhead.
import SwiftUI

struct FilmLabPanel: View {
  let photo: Photo
  @Environment(Model.self) private var m
  @State private var tab = Tab.film
  @State private var analyzing = false
  @State private var usedDraft: String?
  @AppStorage("editor.sliderPresets") private var stored = Data()
  @State private var naming = false
  @State private var styleName = ""

  enum Tab: String, CaseIterable, Identifiable {
    case film = "Film"
    case tone = "Tone"
    case color = "Color"
    case curve = "Curve"
    case detail = "Detail"
    case local = "Local"
    case split = "Split"
    case repair = "Repair"
    var id: String { rawValue }
    var title: String { switch self { case .tone: "Light"; case .color: "Colour"; case .local: "Dodge/Burn"; default: rawValue } }
    var symbol: String { switch self { case .film: "film"; case .tone: "sun.max"; case .color: "paintpalette"; case .curve: "point.topleft.down.to.point.bottomright.curvepath"; case .detail: "triangle"; case .local: "circle.lefthalf.filled"; case .split: "circle.grid.2x1"; case .repair: "bandage" } }
  }

  private var recipe: FilmLab.Recipe { photo.filmLab ?? FilmLab.Recipe() }
  private var isBW: Bool { recipe.filmType == .bw }
  /// Film Lab 2; nil while this photo uses the older conversion
  private var print: FilmPrint? { recipe.print.flatMap(FilmPrint.init(text:)) }
  private func change(_ f: (inout FilmPrint) -> Void) { guard var q = print else { return }; f(&q); update { $0.print = q.text } }
  private func bind(_ s: FilmPrint.Slider, scale: Double = 100) -> Binding<Double> { Binding(get: { ((print?[s] ?? 0) * scale).rounded() }, set: { v in change { $0[s] = v / scale } }) }
  private func slider(_ title: String, _ s: FilmPrint.Slider, _ range: ClosedRange<Double> = -100...100, scale: Double = 100, unit: String = "", left: String? = nil, right: String? = nil) -> some View { LabSlider(title: title, value: bind(s, scale: scale), range: range, defaultValue: s.normal * scale, unit: unit, left: left, right: right) }

  private var tabs: [Tab] { print == nil ? (isBW ? [.film, .tone] : [.film, .tone, .color, .split]) : isBW ? [.film, .tone, .curve, .detail, .local, .repair] : [.film, .tone, .color, .curve, .detail, .local, .repair] }
  private var tools: Binding<PrintTools>? { print == nil ? nil : Binding(get: { print?.tools ?? PrintTools() }, set: { t in change { $0.tools = t } }) }
  private func tool(_ title: String, _ k: WritableKeyPath<PrintTools, Double>, _ range: ClosedRange<Double> = -100...100, normal: Double = 0, scale: Double = 100, unit: String = "", left: String? = nil, right: String? = nil) -> some View {
    LabSlider(title: title, value: Binding(get: { ((print?.tools[keyPath: k] ?? normal) * scale).rounded() }, set: { v in change { $0.tools[keyPath: k] = v / scale } }), range: range, defaultValue: normal * scale, unit: unit, left: left, right: right)
  }
  private func update(_ mutate: (inout FilmLab.Recipe) -> Void) {
    var r = recipe
    mutate(&r)
    m.updateFilmLab(photo, recipe: r)
  }

  private func bind(_ kp: WritableKeyPath<FilmLab.Recipe, Double>) -> Binding<Double> {
    Binding(get: { recipe[keyPath: kp] }, set: { v in update { $0[keyPath: kp] = v } })
  }

  var body: some View {
    VStack(spacing: 0) {
      LabTabs(tab: $tab, tabs: tabs)
      .padding(.bottom, 4)
      .onChange(of: isBW) { _, bw in
        if bw && (tab == .color || tab == .split) { tab = .tone }
      }
      .onChange(of: print != nil) { _, new in if new && tab == .split { tab = isBW ? .tone : .color }; if !new && !tabs.contains(tab) { tab = .film } }
      .onChange(of: photo.version) { _, _ in report = "" }
      .onChange(of: photo.id) { _, _ in report = "" }
      .onDisappear { m.greyPick = false; m.dustTool = nil; m.lightAt = nil }
      .onReceive(NotificationCenter.default.publisher(for: .tool)) { if let t = ($0.object as? String).flatMap(Tab.init(rawValue:)), tabs.contains(t) { tab = t } }

      if print != nil, tab != .curve, tab != .repair { HistogramView(photo: photo, bw: isBW).padding(.horizontal, 14).padding(.bottom, 6) }
      Divider().opacity(0.5)

      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          switch tab {
          case .film: if print != nil { filmTab2 } else { filmTab }
          case .tone: if print != nil { toneTab2 } else { toneTab }
          case .color: if print != nil { colorTab2 } else { colorTab }
          case .curve: if let t = tools { CurveEditor(tools: t, bw: isBW, photo: photo) }
          case .detail: detailTab
          case .local: if let t = tools { LightsView(tools: t, photo: photo, bw: isBW) }
          case .split: splitTab
          case .repair: repairTab
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
      }

      .id(tab)
      .onChange(of: tab) { _, _ in m.greyPick = false; m.dustTool = nil; m.lightAt = nil }
      .onChange(of: photo) { _, _ in m.hairFrom = nil }
      Divider().opacity(0.5)

      HStack(spacing: 10) {
        Button("Cancel") { m.cancelFilmLab() }
          .buttonStyle(.bordered)
        if let s = m.filmLabSession, s.photos.count > 1 {
          Button("Sync Roll") { m.syncFilmLabLook(from: photo) }
            .buttonStyle(.bordered)
            .font(.subheadline)
        }
        Spacer(minLength: 0)
        Button("Undo", systemImage: "arrow.uturn.backward") { m.undoFilmLab(photo) }.labelStyle(.iconOnly).disabled(m.past[photo.id]?.isEmpty != false).keyboardShortcut("z", modifiers: .command).accessibilityIdentifier("undo")
        Button("Redo", systemImage: "arrow.uturn.forward") { m.redoFilmLab(photo) }.labelStyle(.iconOnly).disabled(m.next[photo.id]?.isEmpty != false).keyboardShortcut("z", modifiers: [.command, .shift]).accessibilityIdentifier("redo")
        Button { m.commitFilmLab() } label: {
          Text("Apply").fontWeight(.semibold)
        }
        .buttonStyle(.borderedProminent)
        .foregroundStyle(.black)
        .accessibilityIdentifier("filmlab-apply")
        .disabled(m.plugBusy)
      }
      .lineLimit(1)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
    }
    .disabled(analyzing)
  }

  // MARK: Film Lab 2
  private var method: some View {
    Picker("Conversion", selection: Binding(get: { print != nil }, set: { new in
      if new { analyzing = true; Task { @MainActor in defer { analyzing = false; m.progress = "" }; await m.learnFilm([photo]) } } else { update { $0.print = nil } }
    })) { Text("Film Lab 2").tag(true); Text("Classic").tag(false) }
      .pickerStyle(.segmented)
  }
  /// all saved presets; the styles among them are the user's own
  private var presets: [SliderPreset] { (try? JSONDecoder().decode([SliderPreset].self, from: stored)) ?? [] }
  private func save(_ l: [SliderPreset]) { guard let d = try? JSONEncoder().encode(l) else { return }; stored = d; m.syncNow() }
  private var styles: some View {
    HStack(spacing: 10) {
      Menu {
        ForEach(Array(FilmPrint.styles(bw: isBW).enumerated()), id: \.offset) { i, name in Button(name) { change { $0.style(i) } } }
        let mine = presets.filter(\.isFilmStyle)
        if !mine.isEmpty { Section("My styles") { ForEach(mine) { s in Button(s.name) { change { $0.apply(s) } } } } }
        Section {
          Button("Save as Style…", systemImage: "plus.circle") { styleName = ""; naming = true }
          if !mine.isEmpty { Menu("Delete Style") { ForEach(mine) { s in Button(s.name, role: .destructive) { save(presets.filter { $0.id != s.id }) } } } }
        }
      } label: { Label("Style", systemImage: "camera.filters").frame(maxWidth: .infinity) }
      Menu {
        Button("Photo Before", systemImage: "arrow.left") { m.matchFilmLab(photo, -1) }
        Button("Photo After", systemImage: "arrow.right") { m.matchFilmLab(photo, 1) }
      } label: { Label("Match", systemImage: "equal.circle").frame(maxWidth: .infinity) }
    }
    .buttonStyle(.bordered).font(.subheadline)
    .alert("Save as Style", isPresented: $naming) {
      TextField("Name", text: $styleName)
      Button("Cancel", role: .cancel) {}
      Button("Save") { let n = String(styleName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)); if let q = print, !n.isEmpty { save(presets + [q.preset(named: n)]) } }
    } message: { Text("Keeps the look and sliders, not exposure or Correct Light. It reaches your other devices when they sync.") }
  }
  private var filmType: some View {
    Picker("Film Type", selection: Binding(get: { recipe.filmType }, set: { v in update { r in r.filmType = v; if var q = r.print.flatMap(FilmPrint.init(text:)) { q.bw = v == .bw; r.print = q.text } } })) {
      ForEach(FilmLab.FilmType.allCases) { Text($0.rawValue).tag($0) }
    }.pickerStyle(.segmented)
  }
  @ViewBuilder private var filmTab2: some View {
    if let q = print {
      method
      if let draft = ThumbnailDraft.read(photo.id) {
        Button(usedDraft == photo.id ? "Draft applied" : "Use preview draft") {
          change { draft.apply(&$0) }
          usedDraft = photo.id
          m.filmLabSession?.usedDrafts.insert(photo.id)
        }.buttonStyle(.bordered).disabled(usedDraft == photo.id)
      }
      if q.old {
        VStack(alignment: .leading, spacing: 6) {
          Button { m.renewFilmLab() } label: { Label("Use New Colours", systemImage: "sparkles").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).foregroundStyle(.black)
          Text("This edit uses the earlier tone controls. Update selected photos for the new highlight response. Your sliders stay.").font(.caption).foregroundStyle(.secondary)
        }
      }
      filmType
      if !isBW {
        VStack(alignment: .leading, spacing: 6) {
          Text("Look").font(.subheadline)
          Picker("Look", selection: Binding(get: { q.look }, set: { v in change { $0.look = v } })) { ForEach(FilmPrint.Look.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
          if q.look != .accurate { LabSlider(title: "Look Strength", value: Binding(get: { ((1 - q[.lookLess]) * 100).rounded() }, set: { v in change { $0[.lookLess] = 1 - v / 100 } }), range: 0...100, defaultValue: 100, unit: "%") }
        }
      }
      styles
      slider("Exposure", .exposure, scale: 50)
      slider("Contrast", .contrast)
      if !isBW {
        Button { m.greyPick.toggle() } label: { Label(m.greyPick ? "Tap something grey in the photo" : "Set Grey", systemImage: "eyedropper").frame(maxWidth: .infinity) }
          .buttonStyle(.bordered).tint(m.greyPick ? .film : nil)
        Text("Colours come from the whole roll. Film: \(q.film).").font(.caption).foregroundStyle(.secondary)
      }
      if q.room > 0.7 { Label(String(format: "This scan used little of the sensor. About %.0f× the shutter time would give cleaner colours.", pow(2, (q.room * 2).rounded(.down) / 2)), systemImage: "lightbulb").font(.caption).foregroundStyle(.secondary) }
      HStack(spacing: 10) {
        Button { reanalyze() } label: { Text("Learn Film Again").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
        Button("Reset Look") { update { r in if var q = r.print.flatMap(FilmPrint.init(text:)) { q.reset(); r.print = q.text } }; reanalyze() }.buttonStyle(.bordered)
      }.font(.subheadline)
    }
  }
  @ViewBuilder private var toneTab2: some View {
    slider("Exposure", .exposure, scale: 50)
    slider("Contrast", .contrast)
    Divider().opacity(0.4)
    slider("Highlights", .highlights, left: "Recover", right: "Brighten")
    if print?.old == true { Button("Update tone controls for this photo") { change { $0.renew() } }.buttonStyle(.bordered) }
    if print?.oldTone == true {
      Button { change { $0.tools.tone = 2 } } label: { Label("Use New Shadows, Whites and Blacks", systemImage: "sparkles").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
      Text("This edit keeps the sliders of 3.9, which could crush blacks and shift their colour. The new ones keep every step. Check the photo afterwards.").font(.caption).foregroundStyle(.secondary)
    }
    slider("Shadows", .shadows)
    slider("Whites", .whites, left: "Faded", right: "Bright")
    slider("Blacks", .blacks, left: "Deep", right: "Faded")
    if isBW { Divider().opacity(0.4)
      slider("Toning", .warmth, left: "Cold", right: "Sepia")
      slider("Toning Tint", .tint, left: "Green", right: "Magenta")
      slider("Shadow Toning", .shadowWarmth, left: "Cold", right: "Sepia")
      slider("Highlight Toning", .highlightWarmth, left: "Cold", right: "Sepia") }
  }
  @ViewBuilder private var detailTab: some View {
    if let q = print {
      Text("Sharpness").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      tool("Sharpen", \.sharp, 0...100)
      tool("Radius", \.radius, 1...8, normal: 3, scale: 1, unit: " px", left: "Fine", right: "Wide")
      if photo.shot?.info.period == 6 {
        LabSlider(title: "Scan Detail", value: Binding(get: { q.detail.rounded() }, set: { v in change { $0.detail = v } }), range: 0...100, defaultValue: FilmPrint.usualDetail, unit: "%", left: "As scanned", right: "Sharpest film")
      }
      Text("Sharpen follows contours and leaves the grain between them alone. Scan Detail takes out the blur of the scanning lens. Zoom in to judge both.").font(.caption).foregroundStyle(.secondary)
      Divider().opacity(0.4)
      Text("Grain").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      if photo.shot?.info.period == 6 {
        Toggle("True Grain", isOn: Binding(get: { q.tools.real > 0 }, set: { v in change { $0.tools.real = v ? 1 : 0 } })).font(.subheadline).accessibilityIdentifier("true-grain")
        Text("The film holds finer grain than the scan shows: the scanning lens blurs it. True Grain sharpens the grain together with the picture, closer to what is on the film. Off, grain stays as soft as it was scanned.").font(.caption).foregroundStyle(.secondary)
      }
      tool("Even Grain", \.even, 0...100, unit: "%", left: "As scanned", right: "Even")
      tool("Grain", \.grain, left: "Smoother", right: "Stronger")
      Text("Thin, underexposed parts of a negative print up to five times grainier than the rest. Even Grain brings them back to what the film shows at a normal exposure. It adds nothing that is not in the scan.").font(.caption).foregroundStyle(.secondary)
      Divider().opacity(0.4)
      Text("Presence").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      tool("Clarity", \.clarity, left: "Softer", right: "Clearer")
      tool("Contrast Mask", \.mask, left: "Deeper", right: "Open shadows")
      Text("The contrast mask is the darkroom way to fit a bright sky and dark ground on one print: large areas move closer together, small detail keeps its contrast.").font(.caption).foregroundStyle(.secondary)
      Divider().opacity(0.4)
      tool("Vignette", \.vignette, left: "Darker", right: "Brighter")
      if q.tools.vignette != 0 { tool("Vignette Middle", \.middle, 0...100, normal: 0.5, unit: "%", left: "Small", right: "Large") }
      Button("Reset Detail") { change { let n = PrintTools(); $0.tools.sharp = 0; $0.tools.radius = n.radius; $0.tools.grain = 0; $0.tools.even = 0; $0.tools.real = 0; $0.tools.clarity = 0; $0.tools.mask = 0; $0.tools.vignette = 0; $0.tools.middle = n.middle; $0.detail = FilmPrint.usualDetail } }.buttonStyle(.bordered).font(.subheadline)
    }
  }
  @State private var report = ""
  @State private var checking = false
  private func repairPicker(_ title: String, _ s: FilmPrint.Slider) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).font(.subheadline)
      Picker(title, selection: bind(s, scale: 1)) {
        Text("Off").tag(-1.0); Text("Auto").tag(0.0); Text("On").tag(1.0)
      }.pickerStyle(.segmented)
    }
  }
  private func inspectScan() {
    guard let engine = m.engine, let info = photo.shot?.info else { return }
    let file = photo.src.file, settings = photo.s, version = photo.version
    let quality = fileQuality(settings, best: true, clean: ExportOptions.load().clean, period: info.period)
    checking = true
    Task { @MainActor in
      defer { checking = false }
      do {
        let r = try await engine.raw.run {
          try engine.withRaw(file, marks: DustMarks.text(settings)) { h, _ -> NRScanReport in
            var w: Int32 = 0, height: Int32 = 0, scale = [Float](repeating: 0, count: 3), out = NRScanReport()
            guard nr_raw_full(h.h, quality, &w, &height, &scale) != nil, nr_raw_report(h.h, &out) != 0 else { throw Fail("Could not check this scan") }
            return out
          }
        }
        guard photo.version == version else { return }
        report = "Sensor map • \(r.spots) spots, \(r.calibrated) pixels corrected\nThis frame • \(r.hot) isolated pixel candidates, \(r.dust) dust marks repaired" + (r.lens != 0 ? "\nLens fringes corrected" : "")
      } catch { report = error.localizedDescription }
    }
  }
  @ViewBuilder private var dustTool: some View {
    let marks = DustMarks(photo.s)
    VStack(alignment: .leading, spacing: 8) {
      Text("Remove by hand").font(.subheadline)
      Picker("Remove by hand", selection: Binding(get: { m.dustTool }, set: { m.dustTool = $0 })) {
        Text("Off").tag(Model.DustTool?.none); Text("Dust").tag(Model.DustTool?.some(.dot)); Text("Hair").tag(Model.DustTool?.some(.hair))
      }.pickerStyle(.segmented).accessibilityIdentifier("dust-tool")
      if let tool = m.dustTool {
        Text(tool == .dot ? "Zoom in and tap the dust. Tap a ring to bring that spot back." : m.hairFrom == nil ? "Zoom in and tap one end of the hair. For a curved hair, do it in pieces." : "Now tap the other end.").font(.caption).foregroundStyle(.secondary)
        LabSlider(title: "Size", value: Binding(get: { m.dustSize }, set: { m.dustSize = $0 }), range: 5...40, defaultValue: 14, unit: "")
      }
      if !marks.list.isEmpty {
        HStack {
          Text(marks.list.count == 1 ? "1 mark removed" : "\(marks.list.count) marks removed").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Undo Last") { var x = marks; x.list.removeLast(); m.setDust(photo, x) }
          Button("Bring All Back", role: .destructive) { m.setDust(photo, DustMarks()) }
        }.font(.subheadline).buttonStyle(.bordered)
      }
    }
  }
  @ViewBuilder private var repairTab: some View {
    if let info = photo.shot?.info, let q = print {
      Label(info.model + (info.period == 6 ? " · X-Trans" : " · Bayer"), systemImage: "camera").font(.subheadline.bold())
      dustTool
      Divider().opacity(0.4)
      repairPicker("Dust and hairs", .dust)
      repairPicker("Lens colour fringes", .fringe)
      Text("Auto follows Clean up film scans for X-Trans. On and Off override it. Zoom in to check repairs on the full scan. Automatic dust removal leaves detailed areas such as faces alone. Use Dust or Hair above for those.").font(.caption).foregroundStyle(.secondary)
      slider("Colour noise", .chroma, 0...100, unit: "%")
      slider("Smooth grain", .grain, 0...100, unit: "%")
      Text("Use Colour noise for coloured speckles. Leave Smooth grain at zero to keep the film texture.").font(.caption).foregroundStyle(.secondary)
      if info.period == 6 {
        LabSlider(title: "Scan Detail", value: Binding(get: { q.detail.rounded() }, set: { v in change { $0.detail = v } }), range: 0...100, defaultValue: FilmPrint.usualDetail, unit: "%")
      }
      Text(info.period == 2 && q.old ? "Update this conversion for automatic Bayer pixel repair." : "Isolated sensor pixels are checked during development. The roll map corrects recurring spots when available.").font(.caption).foregroundStyle(.secondary)
      Button(checking ? "Checking…" : "Check this scan") { inspectScan() }.buttonStyle(.bordered).disabled(checking)
      if !report.isEmpty { Text(report).font(.caption.monospacedDigit()) }
      Button("Reset repairs") { change { $0[.dust] = 0; $0[.fringe] = 0; $0[.chroma] = 0; $0[.grain] = 0; $0.detail = FilmPrint.usualDetail } }
    }
  }
  @ViewBuilder private var colorTab2: some View {
    HStack { Button("Neutral") { change { $0[.warmth] = 0 } }; Button("Warm +10") { change { $0[.warmth] = 0.1 } } }.buttonStyle(.bordered)
    slider("Warmth", .warmth, left: "Blue", right: "Yellow")
    slider("Tint", .tint, left: "Green", right: "Magenta")
    slider("Correct Light", .light, 0...100, unit: "%", left: "Keep the mood", right: "Neutral")
    Divider().opacity(0.4)
    slider("Shadow Warmth", .shadowWarmth, left: "Blue", right: "Yellow")
    slider("Shadow Tint", .shadowTint, left: "Green", right: "Magenta")
    slider("Highlight Warmth", .highlightWarmth, left: "Blue", right: "Yellow")
    slider("Highlight Tint", .highlightTint, left: "Green", right: "Magenta")
    Divider().opacity(0.4)
    slider("Saturation", .saturation)
    tool("Vibrance", \.vibrance, left: "Muted", right: "Quiet colours first")
    if let t = tools { MixerView(tools: t) }
    Divider().opacity(0.4)
    slider("Skies", .skies, left: "Cyan", right: "Deep blue")
    slider("Stone and Skin", .stone, left: "Pink", right: "Golden")
    slider("Greens", .leaves, left: "Muted", right: "Rich")
  }

  // MARK: the older conversion
  @ViewBuilder private var filmTab: some View {
    method
    if let a = recipe.analysis {
      HStack {
        Label("Built-in Film Lab", systemImage: "film.stack")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.film)
        Spacer()
        Text(String(format: "%.2f D · %.1f stops", a.densitySpan, a.estimatedStops))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    Picker("Film Type", selection: Binding(
      get: { recipe.filmType },
      set: { v in update { $0.filmType = v } }
    )) {
      ForEach(FilmLab.FilmType.allCases) { Text($0.rawValue).tag($0) }
    }
    .pickerStyle(.segmented)

    HStack {
      Text("Tone Profile").font(.subheadline)
      Spacer()
      Picker("Tone Profile", selection: Binding(
        get: { recipe.toneProfile },
        set: { v in update { $0.toneProfile = v } }
      )) {
        ForEach(FilmLab.ToneProfile.allCases) { Text($0.rawValue).tag($0) }
      }
      .labelsHidden()
      .pickerStyle(.menu)
    }

    if !isBW {
      LabSlider(title: "Auto Color", value: bind(\.autoColor), range: 0...100, defaultValue: 78, unit: "%")
    }

    LabSlider(title: "Border Buffer", value: bind(\.borderBuffer), range: 0...30, defaultValue: 6, unit: "%") { editing in
      if !editing { reanalyze() }
    }

    HStack(spacing: 10) {
      Button { reanalyze() } label: {
        HStack(spacing: 6) {
          if analyzing { ProgressView().controlSize(.small) } else { Image(systemName: "waveform.path.ecg") }
          Text("Re-analyze")
        }
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)

      Button("Reset Look") {
        update { r in
          let kept = r.analysis
          let ft = r.filmType
          let buf = r.borderBuffer
          r = FilmLab.Recipe()
          r.filmType = ft
          r.borderBuffer = buf
          r.analysis = kept
        }
      }
      .buttonStyle(.bordered)
    }
    .font(.subheadline)

    Text("Tip: Crop out black film-holder borders before converting, or raise Border Buffer and tap Re-analyze.")
      .font(.caption)
      .foregroundStyle(.secondary)
  }

  @ViewBuilder private var toneTab: some View {
    LabSlider(title: "Brightness", value: bind(\.brightness), range: -100...100, defaultValue: 0)
    LabSlider(title: "Contrast", value: bind(\.contrast), range: -100...100, defaultValue: 0)
    Divider().opacity(0.4)
    LabSlider(title: "Highlights", value: bind(\.highlights), range: -100...100, defaultValue: 0)
    LabSlider(title: "Shadows", value: bind(\.shadows), range: -100...100, defaultValue: 0)
    LabSlider(title: "Whites", value: bind(\.whites), range: -100...100, defaultValue: 0)
    LabSlider(title: "Blacks", value: bind(\.blacks), range: -100...100, defaultValue: 0)
    Divider().opacity(0.4)
    LabSlider(title: "White Clip", value: bind(\.whiteClip), range: -50...50, defaultValue: 0)
    LabSlider(title: "Black Clip", value: bind(\.blackClip), range: -50...50, defaultValue: 0)
    if !isBW {
      Divider().opacity(0.4)
      LabSlider(title: "Saturation", value: bind(\.saturation), range: -100...100, defaultValue: 8)
    }
  }

  @ViewBuilder private var colorTab: some View {
    LabSlider(title: "Warmth", value: bind(\.warmth), range: -100...100, defaultValue: 0, left: "Blue", right: "Yellow")
    LabSlider(title: "Tint", value: bind(\.tint), range: -100...100, defaultValue: 0, left: "Green", right: "Magenta")
    LabSlider(title: "Auto Color", value: bind(\.autoColor), range: 0...100, defaultValue: 78, unit: "%")
    LabSlider(title: "Saturation", value: bind(\.saturation), range: -100...100, defaultValue: 8)
    Button("Reset Color Balance") {
      update {
        $0.warmth = 0; $0.tint = 0
        $0.shadowWarmth = 0; $0.shadowTint = 0
        $0.midWarmth = 0; $0.midTint = 0
        $0.highWarmth = 0; $0.highTint = 0
      }
    }
    .buttonStyle(.bordered)
    .font(.subheadline)
  }

  @ViewBuilder private var splitTab: some View {
    Text("Shadows").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    LabSlider(title: "Blue / Yellow", value: bind(\.shadowWarmth), range: -50...50, defaultValue: 0)
    LabSlider(title: "Green / Magenta", value: bind(\.shadowTint), range: -50...50, defaultValue: 0)
    Divider().opacity(0.4)
    Text("Midtones").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    LabSlider(title: "Blue / Yellow", value: bind(\.midWarmth), range: -50...50, defaultValue: 0)
    LabSlider(title: "Green / Magenta", value: bind(\.midTint), range: -50...50, defaultValue: 0)
    Divider().opacity(0.4)
    Text("Highlights").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    LabSlider(title: "Blue / Yellow", value: bind(\.highWarmth), range: -50...50, defaultValue: 0)
    LabSlider(title: "Green / Magenta", value: bind(\.highTint), range: -50...50, defaultValue: 0)
  }

  private func reanalyze() {
    analyzing = true
    Task { @MainActor in
      defer { analyzing = false }
      await m.reanalyzeFilmLab(photo)
    }
  }
}

struct LabSlider: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  let defaultValue: Double
  var unit: String = ""
  var left: String? = nil
  var right: String? = nil
  var onEditingChanged: ((Bool) -> Void)? = nil

  var body: some View {
    VStack(spacing: 2) {
      HStack {
        Text(title).font(.subheadline)
        Spacer()
        Text(formatted).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
      }
      .contentShape(Rectangle())
      .onTapGesture {
        value = defaultValue
        onEditingChanged?(false)
      }
      Slider(value: $value, in: range, step: 1) { editing in
        onEditingChanged?(editing)
      }
      if let left, let right {
        HStack {
          Text(left).font(.caption2).foregroundStyle(.secondary)
          Spacer()
          Text(right).font(.caption2).foregroundStyle(.secondary)
        }
      }
    }
  }

  private var formatted: String {
    let v = Int(value.rounded())
    let sign = v > 0 && range.lowerBound < 0 ? "+" : ""
    return "\(sign)\(v)\(unit)"
  }
}
