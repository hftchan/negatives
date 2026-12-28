import Foundation

/// Non-destructive framing in upright image coordinates. Sampling maps output
/// back to the crop. A single uniform scale keeps all four corners inside it.
struct Framing: Codable, Equatable {
  var angle = 0.0
  var stretch = 0.0

  struct Map {
    let a, b, c, d: Double
    func sample(_ u: Double, _ v: Double) -> (Double, Double) {
      (0.5 + a * (u - 0.5) + b * (v - 0.5), 0.5 + c * (u - 0.5) + d * (v - 0.5))
    }
  }

  func mapping(aspect: Double) -> Map {
    let r = min(15, max(-15, angle)) * .pi / 180
    let k = 1 + min(30, max(-30, stretch)) / 100
    let ratio = aspect.isFinite && aspect > 0 ? aspect : 1
    let a = cos(r) / k, b = sin(r) / ratio, c = -sin(r) * ratio / k, d = cos(r)
    let scale = max(abs(a) + abs(b), abs(c) + abs(d))
    return Map(a: a / scale, b: b / scale, c: c / scale, d: d / scale)
  }
}

struct EditVersion: Codable, Identifiable {
  var id = UUID()
  let name: String
  let snap: String
  let settings: String
  let rotation: Int
  let framing: Framing
  var filmLab: FilmLab.Recipe? = nil
}

struct SliderPreset: Codable, Identifiable {
  struct Entry: Codable {
    let key: String
    let low, high, value: Double
    func matches(_ other: Entry) -> Bool {
      key == other.key && low == other.low && high == other.high && value >= low && value <= high
    }
  }
  var id = UUID()
  let name: String
  let entries: [Entry]
  /// a style of Film Lab 2, not sliders of a plug-in
  var isFilmStyle: Bool { !entries.isEmpty && entries.allSatisfy { $0.key.hasPrefix("film.") } }
}
