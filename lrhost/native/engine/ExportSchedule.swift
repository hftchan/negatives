// Only start new photos when the current budget permits. Let writes that
// are already in progress finish, even if the phone heats up or the user stops.
struct ExportSchedule {
  enum Heat { case normal, serious, critical }

  static func limit(pixels: Int, available: Int, heat: Heat, lowPower: Bool, large: Bool) -> Int {
    guard pixels > 0, heat != .critical else { return 1 }
    let bytesPerPixel = available / pixels
    let memory = bytesPerPixel >= 90 ? 3 : (bytesPerPixel >= 55 ? 2 : 1)
    if heat == .serious || lowPower { return min(memory, large ? 1 : 2) }
    return min(memory, large ? 2 : 3)
  }

  let count: Int
  private(set) var next = 0
  private(set) var running = 0

  mutating func start(upTo limit: Int) -> Range<Int> {
    let first = next
    let n = min(count - next, max(0, limit - running))
    next += n
    running += n
    return first..<next
  }

  mutating func finishedOne() { running -= 1 }
}
