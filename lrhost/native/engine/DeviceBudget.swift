import Foundation

/// Limit retained previews and simultaneous RAW decodes independently of
/// render threads. The system can change the process allowance at runtime.
struct DeviceBudget {
  let conservative: Bool
  var workingPhotos: Int { conservative ? 16 : 40 }
  var decodedRaws: Int { conservative ? 2 : 3 }
  var previewBytes: Int { (conservative ? 96 : 192) << 20 }
  func decoders(cores: Int) -> Int { min(max(cores, 2), conservative ? 4 : 6) }

  func exportLimit(pixels: Int, available: Int, heat: ExportSchedule.Heat, lowPower: Bool, large: Bool) -> Int {
    let limit = ExportSchedule.limit(pixels: pixels, available: available, heat: heat, lowPower: lowPower, large: large)
    return conservative ? min(limit, large ? 1 : 2) : limit
  }
}

struct EditorLayout {
  let roomy, side: Bool
  let inspector: CGFloat

  init(size: CGSize, preferred: CGFloat) {
    roomy = size.width >= 760 && size.height >= 500
    side = roomy || (size.width >= 580 && size.width > size.height)
    inspector = roomy ? min(preferred, size.width * 0.46) : min(360, size.width * 0.49)
  }
}
