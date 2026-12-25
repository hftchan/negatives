// Build with test/build.sh audit. Pass a sample RAW, then optionally a host URL
// and the expected number of camera profiles. Only a private temp cache is used.
import Foundation

@main struct Audit {
  static func main() throws {
    let args = CommandLine.arguments
    guard args.count == 2 || args.count == 4 else { throw Fail("audit RAW [host count]") }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = Engine(data: dir.path, cores: 6) { _ in }

    var names = ExportNames()
    let files = ["Photo", "Photo (2)", "photo", "Photo"].map { names.reserve($0, extension: "jpg") }
    precondition(files == ["Photo.jpg", "Photo (2).jpg", "photo (3).jpg", "Photo (4).jpg"])
    precondition(box(["CropLeft": -1, "CropRight": 2]) == [0,0,1,1])
    precondition(box(["CropLeft": 0.8, "CropRight": 0.3]) == [0,0,1,1])
    precondition(box(["CropTop": "nan"]) == [0,0,1,1])
    precondition(box(["CropRight": 0.4]) == [0,0,0.4,1])

    var sensor = NRSensor()
    sensor.w = 8; sensor.h = 3; sensor.pitch = 12
    sensor.base_offset = 8; sensor.base_bytes = 72
    precondition(sensorByteCount(sensor) == 64)
    sensor.base_bytes -= 1
    precondition(sensorByteCount(sensor) == nil)
    sensor.pitch = 7
    precondition(sensorByteCount(sensor) == nil)

    let tables = [curve([0,255,128,90,255,0]), curve([0,0,64,23,255,255])]
    let result = Table.compose(tables)
    precondition(result === Table.compose(tables))
    precondition(result !== Table.compose(Array(tables.reversed())))
    for i in 0..<(Table.N + 2) {
      let x = min(1, Double(i) / Double(Table.N))
      precondition(result.p[i] == Float(tables.reduce(x) { $1.at($0) }))
      precondition(Table.compose([]).p[i] == Float(x))
    }

    let handles = Locked(Set<OpaquePointer>())
    DispatchQueue.concurrentPerform(iterations: 6) { _ in
      try! engine.withRaw(args[1]) { raw, _ in
        handles.use { _ = $0.insert(raw.h) }
      }
    }
    precondition(handles.use { $0.count } == 1)
    try engine.withRawSensor(args[1]) { s, _ in precondition(sensorByteCount(s) != nil) }
    let src = Source(file: args[1], cache: dir.path + "/sample")
    let pic = try engine.withRaw(src.file) { raw, _ -> Pic in
      var w: Int32 = 0, h: Int32 = 0
      guard let data = nr_raw_shrink(raw.h, raw.info.crop.map(Int32.init), Engine.SMALL, &w, &h) else { throw Fail("Preview failed") }
      return Pic(take: data, Int(w), Int(h))
    }
    let file = dir.appendingPathComponent("preview")
    try pic.writeCache(to: file)
    let saved = try Data(contentsOf: file)
    precondition(saved == Data(bytes: pic.p, count: pic.bytes))
    print("PASS names, crop bounds, sensor span, 4098 curve entries, concurrent RAW load, preview bytes")

    if args.count == 4 {
      let expected = Int(args[3])!
      precondition(nr_net_start(dir.path, args[2], 1) != 0)
      precondition(Reply.get("/dcp-pack").code == 200)
      nr_net_offline(1)
      precondition(engine.loadDCPPack() == expected && nr_net_cached(Engine.packPath) == 0)
      nr_net_offline(0)
      precondition(engine.loadDCPPack() == expected && nr_net_cached(Engine.packPath) != 0)
      nr_net_offline(1)
      let offline = Engine(data: dir.path, cores: 6) { _ in }
      precondition(offline.loadDCPPack() == expected)
      print("PASS legacy offline fallback, online migration, offline reload with", expected, "profiles")
    }
  }
}
