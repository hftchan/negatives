import SwiftUI

extension PlugWindow {
  // Node numbers change each time the plug-in opens. Only reuse controls
  // with a unique binding on the active tab and the same numeric range.
  var sliders: [(Node, SliderPreset.Entry)] {
    var values: [(Node, SliderPreset.Entry)] = []
    func visit(_ n: Node) {
      guard !n.hidden, !n.off else { return }
      if n.kind == "tab_view" {
        if n.kids.indices.contains(n.index - 1) { visit(n.kids[n.index - 1]) }
        return
      }
      if let key = n.sliderKey, !key.isEmpty, let lo = n.s["min"]?.number, let hi = n.s["max"]?.number,
         lo < hi, (lo...hi).contains(n.value) {
        values.append((n, .init(key: key, low: lo, high: hi, value: n.value)))
      }
      n.kids.forEach(visit)
    }
    visit(root)
    let counts = Dictionary(grouping: values, by: { $0.1.key })
    return values.filter { counts[$0.1.key]?.count == 1 }
  }

  @MainActor func apply(_ preset: SliderPreset) async -> Int {
    var count = 0
    for entry in preset.entries {
      guard !closed, let (control, _) = sliders.first(where: { entry.matches($0.1) }),
            !control.busy, !control.held else { continue }
      if control.value != entry.value { await control.slideNow(entry.value) }
      count += 1
    }
    if !closed { engine.call("LR.sliding=0") }
    return count
  }
}

struct SliderPresets: View {
  let w: PlugWindow
  @Environment(Model.self) private var m
  @AppStorage("editor.sliderPresets") private var stored = Data()
  @State private var applying = false
  @State private var creating = false
  @State private var name = ""
  @State private var selected = Set<String>()
  @State private var deleting: SliderPreset?
  private var presets: [SliderPreset] { (try? JSONDecoder().decode([SliderPreset].self, from: stored)) ?? [] }
  private func save(_ values: [SliderPreset]) {
    do { stored = try JSONEncoder().encode(values); m.syncNow() }
    catch { m.say(error.localizedDescription) }
  }

  var body: some View {
    Menu {
      Button("Save Sliders…", systemImage: "plus.circle") {
        selected = Set(w.sliders.map { $0.1.key })
        name = ""
        creating = true
      }.disabled(w.sliders.isEmpty)
      ForEach(presets.filter { !$0.isFilmStyle }) { preset in
        Menu(preset.name) {
          Button("Apply Matching Sliders") {
            applying = true
            Task { @MainActor in
              let count = await w.apply(preset)
              applying = false
              m.say("Applied \(count) of \(preset.entries.count) sliders on this tab")
            }
          }
          Button("Delete", systemImage: "trash", role: .destructive) { deleting = preset }
        }
      }
    } label: { Label("Slider Presets", systemImage: "slider.horizontal.3") }
    .disabled(applying || m.plugBusy)
    .confirmationDialog("Delete preset?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { preset in
      Button("Delete “\(preset.name)”", role: .destructive) { save(presets.filter { $0.id != preset.id }) }
    }
    .sheet(isPresented: $creating) {
      NavigationStack {
        Form {
          TextField("Preset name", text: $name)
          Section("Sliders on this tab") {
            ForEach(w.sliders.map { $0.1 }, id: \.key) { entry in
              Toggle(isOn: Binding(get: { selected.contains(entry.key) }, set: { on in
                if on { selected.insert(entry.key) } else { selected.remove(entry.key) }
              })) {
                Text(entry.key)
                Text(J.fmt(entry.value)).monospacedDigit()
              }
            }
          }
        }.navigationTitle("Save Sliders").navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { creating = false } }
            ToolbarItem(placement: .confirmationAction) {
              Button("Save") {
                let entries = w.sliders.map { $0.1 }.filter { selected.contains($0.key) }
                let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
                save(presets + [SliderPreset(name: title, entries: entries)])
                creating = false
              }.disabled(selected.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
          }
      }
    }
  }
}
