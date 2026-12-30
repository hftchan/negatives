// The darkroom tools of Film Lab: histogram, curves, colour mixer, detail, and dodge and burn with handles on the photo.
import SwiftUI

/// A row of tabs with a picture and a word, as in other photo editors. Scrolls when they do not fit.
struct LabTabs: View {
  @Binding var tab: FilmLabPanel.Tab
  let tabs: [FilmLabPanel.Tab]
  var body: some View {
    ScrollViewReader { reader in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 2) {
          ForEach(tabs) { t in
            Button { withAnimation(.snappy(duration: 0.2)) { tab = t } } label: {
              VStack(spacing: 3) {
                Image(systemName: t.symbol).font(.system(size: 18)).frame(height: 22)
                Text(t.title).font(.caption2.weight(tab == t ? .semibold : .regular))
              }
              .foregroundStyle(tab == t ? AnyShapeStyle(Color.film) : AnyShapeStyle(.secondary))
              .frame(minWidth: 56, minHeight: 46).contentShape(Rectangle())
            }
            .buttonStyle(.plain).hoverEffect(.highlight).id(t)
            .accessibilityLabel(t.title).accessibilityAddTraits(tab == t ? .isSelected : []).accessibilityIdentifier("lab-" + t.rawValue)
          }
        }.padding(.horizontal, 10)
      }
      .onChange(of: tab) { _, t in withAnimation { reader.scrollTo(t, anchor: .center) } }
    }
    // not sensoryFeedback: on iPad it reads the view after it is gone, and the app stops (iOS 26.2)
    .onChange(of: tab) { UISelectionFeedbackGenerator().selectionChanged() }
  }
}

/// How often each brightness occurs in the photo as it will be printed. A tap marks on the photo what has no detail left.
struct HistogramView: View {
  let photo: Photo
  let bw: Bool
  @Environment(Model.self) private var m
  @State private var h: Histogram?
  @State private var clipping = false
  var body: some View {
    Button {
      clipping.toggle(); GPU.shared?.clipping = clipping
      NotificationCenter.default.post(name: .redraw, object: nil)
    } label: {
      HistogramPlot(h: h, only: bw ? 3 : nil)
        .frame(height: 52)
        .overlay(alignment: .topLeading) { lamp(h?.low ?? [0, 0, 0], .blue) }
        .overlay(alignment: .topTrailing) { lamp(h?.high ?? [0, 0, 0], .red) }
        .background(.white.opacity(clipping ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Histogram. \(words)").accessibilityHint("Marks lost detail on the photo").accessibilityIdentifier("histogram")
    .task(id: Key(id: photo.id, version: photo.version, ready: photo.shot != nil)) {
      try? await Task.sleep(nanoseconds: 40_000_000)
      guard !Task.isCancelled, let pic = photo.shot?.thumb, let plan = m.plan(photo) else { return }
      let b = box(photo.s)
      let r = await Task.detached(priority: .userInitiated) { Histogram.of(pic, plan, b, space: .sRGB) }.value
      if !Task.isCancelled { h = r }
    }
    .onDisappear { if clipping { clipping = false; GPU.shared?.clipping = false; NotificationCenter.default.post(name: .redraw, object: nil) } }
  }
  private struct Key: Hashable { let id: String, version: Int, ready: Bool }
  private var words: String {
    guard let h else { return "Not ready" }
    let l = (h.low.max() ?? 0) * 100, u = (h.high.max() ?? 0) * 100
    return String(format: "%.1f percent without shadow detail, %.1f percent without highlight detail", l, u)
  }
  /// lit when more than one pixel in a thousand is lost
  private func lamp(_ part: [Double], _ c: Color) -> some View {
    let lost = part.max() ?? 0
    return Image(systemName: lost > 0.001 ? "triangle.fill" : "triangle").font(.system(size: 9)).foregroundStyle(lost > 0.001 ? c : .secondary).padding(6)
  }
}

struct HistogramPlot: View {
  let h: Histogram?
  /// one of the four lines (3: brightness), or all
  var only: Int?
  var body: some View {
    SwiftUI.Canvas { g, size in
      guard let h else { return }
      // the highest bar is often a single one at the end: scale to the rest
      var inside: [Float] = []
      for c in 0..<4 { let from = 256 * c; inside += h.bins[(from + 3)..<(from + 253)] }
      inside.sort()
      let top = Double(max(inside[inside.count * 995 / 1000], 1e-5)) * 1.15
      func line(_ c: Int) -> Path {
        Path { p in
          p.move(to: CGPoint(x: 0, y: size.height))
          for i in 0..<256 {
            let from = 256 * c, before = h.bins[from + max(0, i - 1)], here = h.bins[from + i], after = h.bins[from + min(255, i + 1)]
            let v = Double(before + 2 * here + after) / 4, up: Double = min(1, (v / top).squareRoot())
            p.addLine(to: CGPoint(x: size.width * Double(i) / 255, y: size.height * (1 - up)))
          }
          p.addLine(to: CGPoint(x: size.width, y: size.height)); p.closeSubpath()
        }
      }
      let plain: [Color] = [.red, .green, .blue, .white]
      if let only { g.fill(line(only), with: .color(plain[only].opacity(0.5))); return }
      g.blendMode = .plusLighter
      let own: [Color] = [Color(red: 0.75, green: 0.1, blue: 0.1), Color(red: 0.1, green: 0.6, blue: 0.15), Color(red: 0.12, green: 0.25, blue: 0.8)]
      for c in 0..<3 { g.fill(line(c), with: .color(own[c])) }
    }
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
  }
}

/// Tap to add a point, drag to move it, drag it out of the frame to take it away.
struct CurveEditor: View {
  @Binding var tools: PrintTools
  let bw: Bool
  let photo: Photo
  @Environment(Model.self) private var m
  @Environment(\.horizontalSizeClass) private var across
  private var wide: Bool { across == .regular }
  @State private var which = PrintTools.Curve.all
  @State private var held: Int?
  @State private var gone = false
  @State private var h: Histogram?
  private var points: [PrintTools.Point] { tools.curves[which.rawValue] }
  private var ink: Color { [.white, .red, .green, .blue][which.rawValue] }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      // one row, so that the whole curve stays in view on a phone
      HStack(spacing: 2) {
        if !bw {
          ForEach(PrintTools.Curve.allCases) { c in
            Button { which = c } label: {
              Circle().fill([Color(white: 0.8), .red, .green, .blue][c.rawValue]).frame(width: 18, height: 18).padding(5)
                .overlay { Circle().stroke(which == c ? Color.white : .clear, lineWidth: 2) }.frame(width: 38, height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(c.title).accessibilityAddTraits(which == c ? .isSelected : [])
          }
        }
        Spacer()
        Menu {
          Button("More contrast") { set([(0, 0), (0.25, 0.19), (0.75, 0.81), (1, 1)]) }
          Button("Softer contrast") { set([(0, 0), (0.25, 0.30), (0.75, 0.70), (1, 1)]) }
          Button("Faded blacks") { set([(0, 0.07), (0.2, 0.21), (0.6, 0.61), (1, 1)]) }
          Button("Slide film") { set([(0, 0), (0.18, 0.10), (0.5, 0.52), (0.8, 0.90), (1, 1)]) }
        } label: { Text("Start From") }.padding(.trailing, 12)
        Button("Reset") { tools.curves[which.rawValue] = PrintTools.straight }.disabled(points == PrintTools.straight)
      }.font(.subheadline)
      GeometryReader { g in
        let s = g.size
        ZStack {
          HistogramPlot(h: h, only: which == .all ? 3 : which.rawValue - 1).opacity(0.45)
          Path { p in for i in 1..<4 { let x = s.width * Double(i) / 4, y = s.height * Double(i) / 4; p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: s.height)); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y)) } }.stroke(.white.opacity(0.13), lineWidth: 0.5)
          Path { p in p.move(to: CGPoint(x: 0, y: s.height)); p.addLine(to: CGPoint(x: s.width, y: 0)) }.stroke(.white.opacity(0.2), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
          let line = tools.line(which, 97)
          Path { p in for (i, y) in line.enumerated() { let q = CGPoint(x: s.width * Double(i) / 96, y: s.height * (1 - y)); if i == 0 { p.move(to: q) } else { p.addLine(to: q) } } }.stroke(ink, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
          ForEach(Array(points.enumerated()), id: \.offset) { i, q in
            Circle().fill(held == i ? AnyShapeStyle(Color.film) : AnyShapeStyle(ink)).overlay { Circle().stroke(.black.opacity(0.6), lineWidth: 1) }
              .frame(width: held == i ? 20 : 13, height: held == i ? 20 : 13)
              .opacity(gone && held == i ? 0.25 : 1)
              .position(x: s.width * q.x, y: s.height * (1 - q.y))
          }
        }
        .background(.white.opacity(0.04)).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .highPriorityGesture(DragGesture(minimumDistance: 0)
          .onChanged { v in touch(v.startLocation, v.location, s) }
          .onEnded { _ in if gone, let i = held { tools.curves[which.rawValue].remove(at: i) }; held = nil; gone = false })
      }
      .frame(maxWidth: wide ? 420 : .infinity).frame(height: wide ? 320 : 160)
      .accessibilityLabel("\(which.title) curve, \(points.count) points").accessibilityIdentifier("curve")
      Text("Tap to add a point. Drag a point out of the frame to remove it. The All curve keeps the colours as they are.").font(.caption).foregroundStyle(.secondary)
    }
    .task(id: photo.version) {
      try? await Task.sleep(nanoseconds: 60_000_000)
      guard !Task.isCancelled, let pic = photo.shot?.thumb, let plan = m.plan(photo) else { return }
      let b = box(photo.s), r = await Task.detached(priority: .userInitiated) { Histogram.of(pic, plan, b, space: .sRGB) }.value
      if !Task.isCancelled { h = r }
    }
    .onChange(of: held) { UISelectionFeedbackGenerator().selectionChanged() }
  }
  private func set(_ l: [(Double, Double)]) { tools.curves[which.rawValue] = l.map { PrintTools.Point(x: $0.0, y: $0.1) } }
  private func touch(_ from: CGPoint, _ at: CGPoint, _ s: CGSize) {
    guard s.width > 0, s.height > 0 else { return }
    var l = points; let x = min(1, max(0, at.x / s.width)), y = min(1, max(0, 1 - at.y / s.height))
    if held == nil {
      func far(_ q: PrintTools.Point) -> Double { hypot(q.x * s.width - from.x, (1 - q.y) * s.height - from.y) }
      if let i = l.indices.min(by: { far(l[$0]) < far(l[$1]) }), far(l[i]) < 26 { held = i }
      else {
        guard l.count < PrintTools.mostPoints else { return }
        let i = l.firstIndex { $0.x > x } ?? l.count
        // no closer than a hair to its neighbours
        if i > 0, x - l[i - 1].x < 0.02 { return }; if i < l.count, l[i].x - x < 0.02 { return }
        l.insert(.init(x: x, y: y), at: i); held = i; tools.curves[which.rawValue] = l; return
      }
    }
    guard let i = held, l.indices.contains(i) else { return }
    let edge = i == 0 || i == l.count - 1
    gone = !edge && (at.x < -24 || at.y < -24 || at.x > s.width + 24 || at.y > s.height + 24)
    let low = i > 0 ? l[i - 1].x + 0.02 : 0, high = i < l.count - 1 ? l[i + 1].x - 0.02 : 1
    guard low <= high else { return }
    let q = PrintTools.Point(x: min(high, max(low, x)), y: y)
    if q != l[i] { l[i] = q; tools.curves[which.rawValue] = l }
  }
}

/// Eight colours, each with its own hue, saturation and brightness
struct MixerView: View {
  @Binding var tools: PrintTools
  @State private var colour = 0
  static let inks: [Color] = [Color(red: 0.90, green: 0.26, blue: 0.24), Color(red: 0.93, green: 0.55, blue: 0.20), Color(red: 0.90, green: 0.80, blue: 0.25), Color(red: 0.33, green: 0.72, blue: 0.33), Color(red: 0.25, green: 0.75, blue: 0.75), Color(red: 0.25, green: 0.48, blue: 0.92), Color(red: 0.55, green: 0.36, blue: 0.88), Color(red: 0.88, green: 0.32, blue: 0.68)]
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Colour Mixer").font(.subheadline)
        Spacer()
        if tools.mix[colour] != [0, 0, 0] { Button("Reset \(PrintTools.colours[colour])") { tools.mix[colour] = [0, 0, 0] }.font(.caption) }
      }
      HStack(spacing: 0) {
        ForEach(0..<8, id: \.self) { i in
          Button { colour = i } label: {
            Circle().fill(Self.inks[i]).frame(width: 26, height: 26)
              .overlay { Circle().stroke(.white, lineWidth: colour == i ? 2.5 : 0).padding(-3) }
              .overlay(alignment: .bottom) { if tools.mix[i] != [0, 0, 0] { Circle().fill(.white).frame(width: 5, height: 5).offset(y: 10) } }
              .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityLabel(PrintTools.colours[i]).accessibilityAddTraits(colour == i ? .isSelected : [])
        }
      }
      ForEach(Array(["Hue", "Saturation", "Brightness"].enumerated()), id: \.offset) { k, name in
        LabSlider(title: name, value: Binding(get: { (tools.mix[colour][k] * 100).rounded() }, set: { tools.mix[colour][k] = $0 / 100 }), range: -100...100, defaultValue: 0,
                  left: k == 0 ? "To \(PrintTools.colours[(colour + 7) % 8].lowercased())" : nil, right: k == 0 ? "To \(PrintTools.colours[(colour + 1) % 8].lowercased())" : nil)
      }
    }
    .onChange(of: colour) { UISelectionFeedbackGenerator().selectionChanged() }
  }
}

/// Dodge and burn: more or less light on a part of the print
struct LightsView: View {
  @Binding var tools: PrintTools
  let photo: Photo
  let bw: Bool
  @Environment(Model.self) private var m
  private var at: Int? { m.lightAt.flatMap { tools.lights.indices.contains($0) ? $0 : nil } }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        add("Circle", "circle.dashed", .ellipse); add("Gradient", "square.bottomhalf.filled", .gradient); add("Around", "circle.square", .outside)
      }.disabled(tools.lights.count >= PrintTools.mostLights)
      if tools.lights.isEmpty {
        Text("Dodge and burn as under an enlarger: a part of the print gets more or less light, and its colours stay true. Add a circle for a face, a gradient for a sky, or Around for everything but the subject.").font(.caption).foregroundStyle(.secondary)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(Array(tools.lights.enumerated()), id: \.offset) { i, l in
              Button { m.lightAt = at == i ? nil : i } label: { Label("\(i + 1)", systemImage: l.kind.symbol).font(.subheadline.weight(at == i ? .semibold : .regular)).padding(.horizontal, 10).padding(.vertical, 6).background(at == i ? AnyShapeStyle(Color.film.opacity(0.35)) : AnyShapeStyle(.white.opacity(0.08)), in: Capsule()) }
                .buttonStyle(.plain).accessibilityLabel("\(l.kind.title) \(i + 1)")
            }
          }
        }
      }
      if let i = at {
        LabSlider(title: "Exposure", value: bind(i, \.exposure, 100), range: -200...200, defaultValue: 0, left: "Darker", right: "Brighter")
        if !bw {
          LabSlider(title: "Warmth", value: bind(i, \.warmth, 100), range: -100...100, defaultValue: 0, left: "Blue", right: "Yellow")
          LabSlider(title: "Tint", value: bind(i, \.tint, 100), range: -100...100, defaultValue: 0, left: "Green", right: "Magenta")
        }
        if tools.lights[i].kind != .gradient { LabSlider(title: "Soft Edge", value: bind(i, \.feather, 100), range: 0...100, defaultValue: 60, unit: "%") }
        HStack {
          Button("Duplicate", systemImage: "plus.square.on.square") { var l = tools.lights[i]; l.x = min(0.95, l.x + 0.08); if l.kind == .gradient { l.x2 = min(0.98, l.x2 + 0.08) }; tools.lights.append(l); m.lightAt = tools.lights.count - 1 }.disabled(tools.lights.count >= PrintTools.mostLights)
          Spacer()
          Button("Remove", systemImage: "trash", role: .destructive) { m.lightAt = nil; tools.lights.remove(at: i) }
        }.buttonStyle(.bordered).font(.subheadline)
        Text("Drag the dots on the photo to move and size it.").font(.caption).foregroundStyle(.secondary)
      }
    }
    .onChange(of: photo.id) { _, _ in m.lightAt = nil }
  }
  private func bind(_ i: Int, _ k: WritableKeyPath<PrintTools.Light, Double>, _ scale: Double) -> Binding<Double> {
    Binding(get: { tools.lights.indices.contains(i) ? (tools.lights[i][keyPath: k] * scale).rounded() : 0 }, set: { v in if tools.lights.indices.contains(i) { tools.lights[i][keyPath: k] = v / scale } })
  }
  private func add(_ name: String, _ symbol: String, _ kind: PrintTools.Light.Kind) -> some View {
    Button {
      let c = photo.crop; var l = PrintTools.Light(); l.kind = kind; l.x = c.midX; l.y = c.midY
      // a gradient comes from the top of the picture as it is seen
      if kind == .gradient { let q = photo.rot & 3, d = [(0.0, -1.0), (-1, 0), (0, 1), (1, 0)][q]; l.x = c.midX + d.0 * c.width * 0.42; l.y = c.midY + d.1 * c.height * 0.42; l.x2 = c.midX; l.y2 = c.midY; l.exposure = -0.5 }
      else { let k = photo.shot.map { Double($0.w) / Double(max(1, $0.h)) } ?? 1.5; l.x2 = 0.22 * min(c.width, c.height / k * 1.2); l.y2 = l.x2 * k; l.exposure = kind == .ellipse ? 0.5 : -0.5 }
      tools.lights.append(l); m.lightAt = tools.lights.count - 1
    } label: { Label(name, systemImage: symbol).font(.subheadline).lineLimit(1).frame(maxWidth: .infinity) }.buttonStyle(.bordered).accessibilityIdentifier("light-" + name)
  }
}
extension PrintTools.Light.Kind {
  var symbol: String { switch self { case .ellipse: "circle.dashed"; case .gradient: "square.bottomhalf.filled"; case .outside: "circle.square" } }
  var title: String { switch self { case .ellipse: "Circle"; case .gradient: "Gradient"; case .outside: "Around" } }
}

/// The dots on the photo that move and size the chosen light. Only the dots take touches: zooming and panning go on below them.
struct LightHandles: View {
  let photo: Photo
  let port: Viewport
  @Environment(Model.self) private var m
  @State private var start: PrintTools.Light?
  private var print: FilmPrint? { photo.filmLab?.print.flatMap(FilmPrint.init(text:)) }
  var body: some View {
    let a = port.place(photo)
    if let i = m.lightAt, let l = print?.tools.lights[safe: i], a.at.width > 0 {
      let v = { (x: Double, y: Double) in port.toView(photo, x, y, a) }
      ZStack {
        shape(l, v).stroke(.black.opacity(0.5), lineWidth: 3).allowsHitTesting(false)
        shape(l, v).stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: l.kind == .gradient ? [] : [6, 4])).allowsHitTesting(false)
        if l.kind == .gradient {
          dot(v(l.x, l.y), "Full strength") { l, p, _ in l.x = p.x; l.y = p.y }
          dot(v(l.x2, l.y2), "No effect", small: true) { l, p, _ in l.x2 = p.x; l.y2 = p.y }
        } else {
          dot(v(l.x, l.y), "Middle") { l, p, _ in l.x = p.x; l.y = p.y }
          dot(v(l.x + l.x2, l.y), "Width", small: true) { l, p, s in l.x2 = max(0.01, abs(p.x - s.x)) }
          dot(v(l.x, l.y + l.y2), "Height", small: true) { l, p, s in l.y2 = max(0.01, abs(p.y - s.y)) }
        }
      }
      .coordinateSpace(name: "lights").accessibilityIdentifier("light-handles")
    }
  }
  private func shape(_ l: PrintTools.Light, _ v: (Double, Double) -> CGPoint) -> Path {
    Path { p in
      if l.kind == .gradient { p.move(to: v(l.x, l.y)); p.addLine(to: v(l.x2, l.y2)); return }
      for k in 0...72 { let t = Double(k) / 36 * .pi, q = v(l.x + l.x2 * cos(t), l.y + l.y2 * sin(t)); if k == 0 { p.move(to: q) } else { p.addLine(to: q) } }
    }
  }
  private func dot(_ at: CGPoint, _ name: String, small: Bool = false, _ f: @escaping (inout PrintTools.Light, CGPoint, PrintTools.Light) -> Void) -> some View {
    Circle().fill(small ? AnyShapeStyle(.white) : AnyShapeStyle(Color.film)).overlay { Circle().stroke(.black.opacity(0.55), lineWidth: 1) }
      .frame(width: small ? 14 : 20, height: small ? 14 : 20).frame(width: 48, height: 48).contentShape(Circle())
      .position(at)
      .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("lights")).onChanged { g in
        guard let i = m.lightAt, var r = photo.filmLab, var q = print, q.tools.lights.indices.contains(i) else { return }
        let from = start ?? q.tools.lights[i]; start = from
        f(&q.tools.lights[i], port.toPhoto(photo, g.location), from)
        r.print = q.text; m.updateFilmLab(photo, recipe: r)
      }.onEnded { _ in start = nil })
      .accessibilityLabel(name)
  }
}
extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }
