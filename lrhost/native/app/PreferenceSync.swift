import Foundation

// Sync individual controls and preset UUIDs. Local layout width, credentials,
// offline mode and the chosen server deliberately stay on each device.
enum PreferenceSync {
  struct Entry: Codable, Equatable {
    var updatedAt: Int64
    var value: String?
  }
  private static let key = "sync.editor.v1"
  private static let presetsKey = "editor.sliderPresets"
  private static let boolKeys = ["editor.strip", "editor.largeThumbs"]

  private static func current(_ defaults: UserDefaults) -> [String: String] {
    var result = [String: String]()
    for name in boolKeys where defaults.object(forKey: name) != nil {
      result[name] = defaults.bool(forKey: name) ? "true" : "false"
    }
    result["editor.grid"] = defaults.string(forKey: "editor.grid")
    result["export"] = defaults.data(forKey: "export")?.base64EncodedString()
    if let data = defaults.data(forKey: presetsKey),
       let presets = try? JSONDecoder().decode([SliderPreset].self, from: data) {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      for preset in presets {
        result["preset." + preset.id.uuidString] = try? encoder.encode(preset).base64EncodedString()
      }
    }
    return result
  }

  @MainActor static func sync(_ defaults: UserDefaults = .standard) async throws {
    let before = current(defaults)
    let old = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
    var edits = old ?? [:]
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    for name in Set(edits.keys).union(before.keys) where edits[name]?.value != before[name] {
      // Existing settings on a newly connected device cannot overwrite newer cloud changes.
      let stamp = old == nil ? 1 : max(now, (edits[name]?.updatedAt ?? 0) + 1)
      edits[name] = Entry(updatedAt: stamp, value: before[name])
    }
    defaults.set(try JSONEncoder().encode(edits), forKey: key)
    let (code, data) = try await SyncClient.request(method: "POST", path: "/sync/preferences",
                                                    body: JSONEncoder().encode(edits))
    guard code == 200 else { throw Fail("Preferences could not sync. Check the mini PC.") }
    let merged = try JSONDecoder().decode([String: Entry].self, from: data)
    guard current(defaults) == before else { return } // do not overwrite a new local adjustment
    var presets = [SliderPreset]()
    for (name, entry) in merged {
      guard let value = entry.value else { continue }
      if boolKeys.contains(name), let flag = Bool(value) { defaults.set(flag, forKey: name) }
      if name == "editor.grid", CropGrid(rawValue: value) != nil { defaults.set(value, forKey: name) }
      if name == "export", let bytes = Data(base64Encoded: value),
         (try? JSONDecoder().decode(ExportOptions.self, from: bytes)) != nil {
        defaults.set(bytes, forKey: name)
      }
      if name.hasPrefix("preset."), let bytes = Data(base64Encoded: value),
         let item = try? JSONDecoder().decode(SliderPreset.self, from: bytes), name == "preset." + item.id.uuidString {
        presets.append(item)
      }
    }
    if merged.keys.contains(where: { $0.hasPrefix("preset.") }) {
      presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      defaults.set(try JSONEncoder().encode(presets), forKey: presetsKey)
    }
    defaults.set(try JSONEncoder().encode(merged), forKey: key)
  }
}
