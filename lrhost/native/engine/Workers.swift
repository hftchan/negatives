import Foundation
/// Threads of our own (Lua and ImageMagick need a deeper stack than the system's queues give) taking jobs from one list. Urgent jobs go first.
final class Workers { private let c = NSCondition(); private var jobs: [() -> Void] = [], timers: [(at: Date, key: String, f: () -> Void)] = []; private(set) var busy = 0
  init(_ name: String, _ n: Int, _ q: QualityOfService = .userInitiated) { for i in 0..<n { let t = Thread { [unowned self] in self.loop() }; t.name = "\(name) \(i)"; t.stackSize = 8 << 20; t.qualityOfService = q; t.start() } }
  func add(urgent: Bool = false, _ f: @escaping () -> Void) { c.lock(); if urgent { jobs.insert(f, at: 0) } else { jobs.append(f) }; c.signal(); c.unlock() }
  /// a later call with the same key replaces the earlier one
  func after(_ ms: Double, _ key: String, _ f: @escaping () -> Void) { c.lock(); timers.removeAll { $0.key == key }; timers.append((Date(timeIntervalSinceNow: ms / 1000), key, f)); c.signal(); c.unlock() }
  var waiting: Int { c.lock(); defer { c.unlock() }; return jobs.count + busy }
  private func loop() { while true { c.lock(); var f: (() -> Void)?; while f == nil { if !jobs.isEmpty { f = jobs.removeFirst(); break }; if let i = timers.indices.min(by: { timers[$0].at < timers[$1].at }) { if timers[i].at.timeIntervalSinceNow <= 0 { f = timers.remove(at: i).f } else { _ = c.wait(until: timers[i].at) } } else { c.wait() } }; busy += 1; c.unlock(); autoreleasepool2 { f!() }; f = nil; c.lock(); busy -= 1; c.unlock() } }
  func run<T>(urgent: Bool = false, _ f: @escaping () throws -> T) async throws -> T { try await withCheckedThrowingContinuation { k in add(urgent: urgent) { k.resume(with: Result { try f() }) } } } }
#if canImport(ObjectiveC)
func autoreleasepool2(_ f: () -> Void) { autoreleasepool(invoking: f) }
#else
func autoreleasepool2(_ f: () -> Void) { f() }
#endif
final class Locked<T> { private let l = NSLock(); private var v: T; init(_ v: T) { self.v = v }; func use<R>(_ f: (inout T) throws -> R) rethrows -> R { l.lock(); defer { l.unlock() }; return try f(&v) } }
/// milliseconds, for measuring
func ms() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
