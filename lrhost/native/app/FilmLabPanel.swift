// Native SwiftUI control panel for the clean-room Built-in Film Lab engine.
// Runs at 120 Hz directly into Metal GPU curves with zero Lua overhead.
import SwiftUI

struct FilmLabPanel: View {
  let photo: Photo
  @Environment(Model.self) private var m
  @State private var tab = Tab.film
  @State private var analyzing = false
  @AppStorage("editor.sliderPresets") private var stored = Data()
  @State private var naming = false
  @State private var styleName = ""

  enum Tab: String, CaseIterable, Identifiable {
    case film = "Film"
    case tone = "Tone"
    case color = "Color"
    case split = "Split"
    var id: String { rawValue }
  }

  private var recipe: FilmLab.Recipe { photo.filmLab ?? FilmLab.Recipe() }
  private var isBW: Bool { recipe.filmType == .bw }
  /// Film Lab 2; nil while this photo uses the older conversion
  private var print: FilmPrint? { recipe.print.flatMap(FilmPrint.init(text:)) }
  private func change(_ f: (inout FilmPrint) -> Void) { guard var q = print else { return }; f(&q); update { $0.print = q.text } }
  private func bind(_ s: FilmPrint.Slider, scale: Double = 100) -> Binding<Double> { Binding(get: { ((print?[s] ?? 0) * scale).rounded() }, set: { v in change { $0[s] = v / scale } }) }
  private func slider(_ title: String, _ s: FilmPrint.Slider, _ range: ClosedRange<Double> = -100...100, scale: Double = 100, unit: String = "", left: String? = nil, right: String? = nil) -> some View { LabSlider(title: title, value: bind(s, scale: scale), range: range, defaultValue: s.normal * scale, unit: unit, left: left, right: right) }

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
      Picker("", selection: $tab) {
        ForEach(Tab.allCases) { t in
          if !(isBW && (t == .color || t == .split)) && !(print != nil && t == .split) {
            Text(t.rawValue).tag(t)
          }
        }
      }
      .pickerStyle(.segmented)
      .padding(.horizontal, 14)
      .padding(.bottom, 8)
      .onChange(of: isBW) { _, bw in
        if bw && (tab == .color || tab == .split) { tab = .tone }
      }
      .onChange(of: print != nil) { _, new in if new && tab == .split { tab = .color } }
      .onDisappear { m.greyPick = false }
      .onReceive(NotificationCenter.default.publisher(for: .tool)) { if let t = ($0.object as? String).flatMap(Tab.init(rawValue:)) { tab = t } }

      Divider().opacity(0.5)

      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          switch tab {
          case .film: if print != nil { filmTab2 } else { filmTab }
          case .tone: if print != nil { toneTab2 } else { toneTab }
          case .color: if print != nil { colorTab2 } else { colorTab }
          case .split: splitTab
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
      }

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
      if q.old {
        VStack(alignment: .leading, spacing: 6) {
          Button { m.renewFilmLab() } label: { Label("Use New Colours", systemImage: "sparkles").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).foregroundStyle(.black)
          Text("Converted with an earlier version. The new one has truer dark colours, whiter whites and less colour cast. Your sliders stay.").font(.caption).foregroundStyle(.secondary)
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
    slider("Highlights", .highlights)
    slider("Shadows", .shadows)
    slider("Whites", .whites, left: "Faded", right: "Bright")
    slider("Blacks", .blacks, left: "Deep", right: "Faded")
    Divider().opacity(0.4)
    LabSlider(title: "Scan Detail", value: Binding(get: { (print?.detail ?? FilmPrint.usualDetail).rounded() }, set: { v in change { $0.detail = v } }), range: 0...100, defaultValue: FilmPrint.usualDetail, unit: "%", left: "As scanned", right: "Sharpest film")
    Text("Takes out the blur of the scanning lens. Zoom in to see it. Fujifilm X-Trans cameras only.").font(.caption).foregroundStyle(.secondary)
    if isBW { Divider().opacity(0.4)
      slider("Toning", .warmth, left: "Cold", right: "Sepia")
      slider("Toning Tint", .tint, left: "Green", right: "Magenta")
      slider("Shadow Toning", .shadowWarmth, left: "Cold", right: "Sepia")
      slider("Highlight Toning", .highlightWarmth, left: "Cold", right: "Sepia") }
  }
  @ViewBuilder private var colorTab2: some View {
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

private struct LabSlider: View {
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
