import SwiftUI

enum CropGrid: String, CaseIterable, Identifiable {
  case off = "Off", thirds = "Thirds", fine = "Fine", golden = "Golden ratio", center = "Crosshair"
  var id: String { rawValue }
  var lines: [CGFloat] {
    switch self {
    case .off: return []
    case .thirds: return [1.0 / 3, 2.0 / 3]
    case .fine: return (1..<8).map { CGFloat($0) / 8 }
    case .golden: return [0.381966, 0.618034]
    case .center: return [0.5]
    }
  }
}

struct GridOverlay: View {
  let rect: CGRect
  let grid: CropGrid
  var body: some View {
    Path { path in
      for t in grid.lines {
        let x = rect.minX + rect.width * t, y = rect.minY + rect.height * t
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
      }
    }.stroke(.white.opacity(0.6), lineWidth: 0.8).shadow(color: .black, radius: 1)
  }
}

struct CropControls: View {
  let photo: Photo
  @Bindable var port: Viewport
  @Binding var crop: CGRect
  @Binding var ratio: Ratio
  @Binding var all: Bool
  @Binding var grid: CropGrid
  let close: () -> Void
  @Environment(Model.self) private var m
  @State private var portrait = false
  private let full = CGRect(x: 0, y: 0, width: 1, height: 1)
  private var ready: [Photo] { photo.roll.photos.filter { $0.shot != nil } }
  var body: some View {
    VStack(spacing: 12) {
      Picker("Framing", selection: Binding(get: { port.draft != nil }, set: { port.draft = $0 ? crop : nil })) {
        Text("Crop").tag(false)
        Text("Straighten").tag(true)
      }.pickerStyle(.segmented)
      if port.draft != nil {
        control("Angle", value: $port.adjustment.angle, range: -15...15, unit: "°")
        control("Stretch", value: $port.adjustment.stretch, range: -30...30, unit: "%")
        Text("Edges zoom to fill the frame. DNG keeps the original geometry.").font(.caption).foregroundStyle(.secondary)
      } else {
        HStack {
          Menu {
            ForEach(Ratio.allCases) { r in
              Button(r.rawValue) { ratio = r; crop = r.fit(full, photo, portrait: portrait) }
            }
          } label: { Label(ratio.rawValue, systemImage: "aspectratio") }.buttonStyle(.bordered)
          Spacer()
          Button("Flip ratio", systemImage: "arrow.triangle.2.circlepath") {
            portrait.toggle()
            crop = ratio.fit(full, photo, portrait: portrait)
          }.disabled(ratio == .free || ratio == .square)
        }
      }
      HStack {
        Label("Grid", systemImage: "grid")
        Spacer()
        Picker("Grid", selection: $grid) { ForEach(CropGrid.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden()
      }
      if ready.count > 1 { Toggle("Apply to all \(ready.count) photos", isOn: $all).font(.subheadline) }
      HStack {
        Button("Cancel", action: close).buttonStyle(.bordered)
        Spacer()
        Button("Reset") {
          crop = full; ratio = .free; port.adjustment = Framing()
          if port.draft != nil { port.draft = full }
        }.buttonStyle(.bordered)
        Spacer()
        Button("Done", action: commit).buttonStyle(.borderedProminent).foregroundStyle(.black)
      }
    }.padding(12)
      .onAppear { portrait = photo.pixels.1 > photo.pixels.0 }
  }
  private func control(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String) -> some View {
    VStack(spacing: 0) {
      HStack {
        Text(label)
        Spacer()
        Button(String(format: "%.1f", value.wrappedValue) + unit) { value.wrappedValue = 0 }
          .monospacedDigit().accessibilityHint("Reset to zero")
      }
      Slider(value: value, in: range, step: 0.1) { Text(label) }
    }
  }
  private func commit() {
    for p in all ? ready : [photo] {
      let rect = p === photo || ratio == .free ? crop : ratio.fit(crop, p, portrait: portrait)
      p.framing = port.adjustment
      m.prepare([p], ["CropLeft": .num(rect.minX), "CropTop": .num(rect.minY),
                      "CropRight": .num(rect.maxX), "CropBottom": .num(rect.maxY)])
    }
    close()
  }
}
