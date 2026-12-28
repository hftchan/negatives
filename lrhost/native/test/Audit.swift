// Build with test/build.sh audit. Pass a sample RAW, then optionally a host URL
// and the expected number of camera profiles. Only a private temp cache is used.
import Foundation

@main struct Audit {
  static func main() throws {
    setvbuf(stdout, nil, _IOLBF, 0) // a stopped test must not swallow what passed before it
    let args = CommandLine.arguments
    guard args.count == 2 || args.count == 4 else { throw Fail("audit RAW [host count]") }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tablet = DeviceBudget(conservative: true)
    let engine = Engine(data: dir.path, cores: 8, budget: tablet) { _ in }
    precondition(nr_cores == 8 && tablet.decoders(cores: 8) == 4)
    precondition(tablet.workingPhotos == 16 && tablet.decodedRaws == 2 && tablet.previewBytes == 96 << 20)
    precondition(DeviceBudget(conservative: false).decoders(cores: 6) == 6)
    for size in [CGSize(width: 834, height: 1194), CGSize(width: 1194, height: 834),
                 CGSize(width: 1024, height: 1366), CGSize(width: 1366, height: 1024)] {
      let layout = EditorLayout(size: size, preferred: 460)
      precondition(layout.roomy && layout.side && size.width - layout.inspector >= 450)
    }
    for w in [320, 393, 507, 694] {
      let layout = EditorLayout(size: CGSize(width: w, height: 834), preferred: 364)
      precondition(!layout.roomy && !layout.side)
    }
    print("PASS iPad 11 and 12.9 layout rules, compact windows and 8-core memory policy")

    for ratio in [0.25, 2.0 / 3.0, 1, 1.5, 3, 9] {
      for angle in [-15.0, -0.1, 0, 0.1, 15] {
        for stretch in [-30.0, 0, 30] {
          let map = Framing(angle: angle, stretch: stretch).mapping(aspect: ratio)
          precondition(map.a * map.d - map.b * map.c > 0)
          for u in [0.0, 0.5, 1] {
            for v in [0.0, 0.5, 1] {
              let (x, y) = map.sample(u, v)
              precondition(abs(x - 0.5) <= 0.500000001 && abs(y - 0.5) <= 0.500000001)
              if angle == 0 && stretch == 0 { precondition(x == u && y == v) }
            }
          }
        }
      }
    }
    let entry = SliderPreset.Entry(key: "exposure", low: -5, high: 5, value: 1.5)
    precondition(!entry.matches(.init(key: "exposure", low: -10, high: 10, value: 1)))
    precondition(!entry.matches(.init(key: "contrast", low: -5, high: 5, value: 1)))
    let preset = SliderPreset(name: "Test", entries: [entry])
    let parsed = try JSONDecoder().decode(SliderPreset.self, from: JSONEncoder().encode(preset))
    precondition(parsed.entries.count == 1 && parsed.entries[0].matches(entry))
    print("PASS 810 framing coordinates and preset round trip")
    let px = 24_000_000
    for large in [true, false] {
      for power in [true, false] {
        for heat in [ExportSchedule.Heat.normal, .serious, .critical] {
          for budget in [0, 54, 55, 89, 90, 200] {
            let cap = ExportSchedule.limit(pixels: px, available: px * budget, heat: heat, lowPower: power, large: large)
            let padLimit = tablet.exportLimit(pixels: px, available: px * budget, heat: heat, lowPower: power, large: large)
            precondition(padLimit == min(cap, large ? 1 : 2))
            let thermal = heat == .critical ? 1 : ((power || heat == .serious) ? 2 : 3)
            precondition(cap == min(budget < 55 ? 1 : (budget < 90 ? 2 : 3), max(1, thermal - (large ? 1 : 0))))
          }
        }
      }
    }
    precondition(ExportSchedule.limit(pixels: 0, available: 1, heat: .normal, lowPower: false, large: false) == 1)
    for count in 0...36 {
      var schedule = ExportSchedule(count: count), assigned = [Int]()
      for cap in [3, 1, 1, 2, 3] + Array(repeating: 2, count: count) {
        let work = schedule.start(upTo: cap)
        precondition(work.isEmpty || schedule.running <= cap)
        assigned.append(contentsOf: work)
        if schedule.running == 0 { break }
        schedule.finishedOne()
      }
      precondition(assigned == Array(0..<count) && schedule.running == 0)
    }
    print("PASS heat, power, memory, changing concurrency and ordered allocation")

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

    let tables = [pointCurve([0,255,128,90,255,0]), pointCurve([0,0,64,23,255,255])]
    let result = Table.compose(tables)
    precondition(result === Table.compose(tables))
    precondition(result !== Table.compose(Array(tables.reversed())))
    for i in 0..<(Table.N + 2) {
      let x = min(1, Double(i) / Double(Table.N))
      precondition(result.p[i] == Float(tables.reduce(x) { $1.at($0) }))
      precondition(Table.compose([]).p[i] == Float(x))
    }

    // Camera calibrations can be single, dual, or in descending temperature order.
    func tag(_ code: Int, _ type: Int, _ numbers: [Int]) -> J {
      var data = Data()
      for n in numbers {
        if type == 3 { data.le16(n) } else { data.le32(n); data.le32(1) }
      }
      return .arr([J(code), J(type), J(numbers.count), .str(data.base64EncodedString())])
    }
    let first = [1,0,0,0,1,0,0,0,1], second = [2,0,0,0,2,0,0,0,2]
    let one = [tag(50721, 10, first), tag(50778, 3, [4])]
    let two = one + [tag(50722, 10, second), tag(50779, 3, [3])]
    let single = try Profile(packTags: one, shared: SharedDCPBlobs([]))
    let reversed = try Profile(packTags: two, shared: SharedDCPBlobs([]))
    precondition(single.cm(tt2xy(3100, 0)) == first.map(Double.init))
    precondition(reversed.cm(tt2xy(5700, 0)) == first.map(Double.init))
    precondition(reversed.cm(tt2xy(2600, 0)) == second.map(Double.init))
    do {
      _ = try Profile(packTags: [tag(50721, 10, first + [1,0,0])], shared: SharedDCPBlobs([]))
      preconditionFailure("Four-channel profile was silently reduced to RGB")
    } catch is Profile.FourChannel {}
    print("PASS single and reversed calibration, explicit four-channel rejection")

    // The plug-in's colour models are Camera Calibration sliders: the same numbers as web/camraw.js, and greys stay grey.
    func colours(_ sliders: [(String, Int)], _ want: [Double]) {
      var o: Obj = [:]
      for (k, v) in sliders { o[k] = J(v) }
      let m: [Double] = calibration(o)!
      for i in 0..<9 { precondition(abs(m[i] - want[i]) < 1e-5) }
      for r in 0..<3 { let sum: Double = m[3 * r] + m[3 * r + 1] + m[3 * r + 2]; precondition(abs(sum - 1) < 1e-12) }
    }
    colours([("RedHue", 15), ("RedSaturation", -10), ("BlueHue", -15)], [1.01384, 0.08695, -0.10079, 0.03734, 0.88622, 0.07644, -0.01069, 0.01514, 0.99555])
    colours([("GreenHue", -70), ("GreenSaturation", 60), ("BlueSaturation", 100)], [1.34086, 0.08706, -0.42792, 0.0025, 1.30438, -0.30688, -0.05116, -0.423, 1.47416])
    precondition(calibration([:]) == nil && calibration(["RedHue": J(0)]) == nil)
    print("PASS colour models")

    let handles = Locked(Set<OpaquePointer>())
    DispatchQueue.concurrentPerform(iterations: 6) { _ in
      try! engine.withRaw(args[1]) { raw, _ in
        handles.use { _ = $0.insert(raw.h) }
      }
    }
    precondition(handles.use { $0.count } == 1)
    try engine.withRawSensor(args[1]) { s, _ in precondition(sensorByteCount(s) != nil) }
    let src = Source(file: args[1], cache: dir.path + "/sample")
    let (pic, prof, neutral) = try engine.withRaw(src.file) { raw, j -> (Pic, Profile, [Double]) in
      var w: Int32 = 0, h: Int32 = 0
      guard let data = nr_raw_shrink(raw.h, raw.info.crop.map(Int32.init), Engine.SMALL, &w, &h) else { throw Fail("Preview failed") }
      let camXYZ = (j["cam_xyz"].array ?? []).compactMap(\.number)
      guard let p = Profile(synthesized: raw.info.model, camXYZ: camXYZ, template: nil) else { throw Fail("Synthesized profile failed") }
      return (Pic(take: data, Int(w), Int(h)), p, raw.info.neutral)
    }
    let file = dir.appendingPathComponent("preview")
    try pic.writeCache(to: file)
    let saved = try Data(contentsOf: file)
    precondition(saved == Data(bytes: pic.p, count: pic.bytes))
    print("PASS names, crop bounds, sensor span, 4098 curve entries, concurrent RAW load, preview bytes")

    // Clean-room FilmLab engine verification (optical density analysis, spline fit, tone profiles, B&W, Codable)
    let t0 = Date().timeIntervalSinceReferenceDate
    let analysis = FilmLab.analyze(pic: pic, profile: prof, neutral: neutral, settings: FULL)
    let analyzeMs = (Date().timeIntervalSinceReferenceDate - t0) * 1000
    precondition(analysis.density.count == 3 && analysis.densitySpan > 0.1 && analysis.estimatedStops > 0.5)
    var recipe = FilmLab.Recipe(analysis: analysis)
    let dev = FilmLab.developSettings(for: recipe)
    for key in ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"] {
      let pts = flat(dev[key] ?? .null)
      precondition(pts.count >= 4 && pts.count % 2 == 0)
      precondition(pts[1] > pts[pts.count - 1], "Negative inversion curve must invert high/low ends")
      for i in stride(from: 2, to: pts.count, by: 2) {
        precondition(pts[i] > pts[i - 2], "Spline X must be strictly increasing")
        precondition(pts[i + 1] <= pts[i - 1] + 0.01, "Inverted spline Y must be non-increasing")
      }
    }
    let recipeData = try JSONEncoder().encode(recipe)
    let decodedRecipe = try JSONDecoder().decode(FilmLab.Recipe.self, from: recipeData)
    precondition(decodedRecipe == recipe)
    recipe.filmType = .bw
    let bwDev = FilmLab.developSettings(for: recipe)
    precondition(bwDev["ConvertToGrayscale"]?.bool == true)
    print(String(format: "PASS FilmLab analysis (%.1f ms, %.2f D / %.1f stops), monotonic splines, B&W & Codable", analyzeMs, analysis.densitySpan, analysis.estimatedStops))

    // Film Lab 2: measuring, storage, the fallback rule, and the renderer's tables against the recipe itself
    do {
      var scan = NFScan(); let edges = nf_scan(pic.p, Int32(pic.w), Int32(pic.h), nil, &scan)
      precondition(NFScan(scan.data)!.data == scan.data)
      // the same edit written by Android (EngineParityTest.kt has the same text): both must read it the same way
      let shared = "1 0.412346 0.31 0.123457 0.0101452 1.18022 -0.0239215 0.0185394 0.888608 -0.00496018 -0.0312 1.234e-05 4 1 0 -0.5 0.765432 0.95 0.12 -0.3 0.25 0 0.2 -0.1 0.5 0 0.05 0.1 -0.2 0.3 0"
      var wire: Obj = ["ToneCurvePV2012": .arr([0, 0, 255, 255]), "ToneCurvePV2012Red": .arr([0, 255, 12.3, 250.1, 255, 0.4]), "ToneCurvePV2012Green": .arr([0, 254.9, 255, 0]), "ToneCurvePV2012Blue": .arr([0, 255, 128, 100.2, 255, 0]), "NegativesFilm": .str("269793 " + shared)]
      precondition(FilmPrint(settings: wire)?.text == shared && FilmPrint(text: shared)!.film == "Kodak film", "the shared edit"); FilmPrint(text: shared)!.write(to: &wire); precondition(wire["NegativesFilm"]?.string == "269793 " + shared)
      let (prints, films) = filmPrints([(scan, 1), (scan, 1), (scan, 0)])
      precondition(prints.count == 3 && films == [0, 0, 1], "another camera is another film")
      var q = prints[0]; q.look = .kodak; q[.warmth] = 0.25; q[.exposure] = -0.5
      let again = FilmPrint(text: q.text)!; precondition(again.text == q.text && again.look == .kodak && abs(again[.warmth] - 0.25) < 1e-6)
      var other = prints[1]; other.copyLook(from: q); precondition(other[.exposure] == -0.5 && other.look == .kodak && other.v[1...3] == prints[1].v[1...3] && other.v[16] == prints[1].v[16])
      q.reset(); precondition(q.text == prints[0].text)
      let (same, _) = filmPrints([(scan, 1), (scan, 1), (scan, 0)]); precondition(same == prints, "the same film gives the same result")
      // a film learned from a whole roll is remembered for a single photo of it; another camera, or too few photos, is not
      let whole = filmPrints([(NFScan, Int32)](repeating: (scan, 1), count: 9)).prints, library = whole.map(\.text), known = FilmPrint.films(library + [q.text])
      precondition(known.count == 1 && known[0].v[4...9] == FilmPrint(text: library[0])!.v[4...9] && FilmPrint.films(Array(library.prefix(7))).isEmpty)
      let alone = filmPrints([(scan, 1)]).prints[0], helped = filmPrints([(scan, 1)], known: known).prints[0]
      func off(_ a: FilmPrint) -> Double { zip(a.v[4...9], whole[0].v[4...9]).map { abs($0 - $1) }.max()! }
      if !(off(helped) < off(alone)) { print("film memory: edges \(edges), whole \(whole[0].text), alone \(alone.text), helped \(helped.text)"); fflush(stdout) }
      precondition(edges == 0 || off(helped) < off(alone), "film memory"); precondition(filmPrints([(scan, 0)], known: known).prints[0] == filmPrints([(scan, 0)]).prints[0])
      print(String(format: "PASS film memory: %.3f from the whole roll instead of %.3f", off(helped), off(alone)))
      var s = FULL; s.merge(FilmLab.developSettings(for: FilmLab.Recipe(analysis: analysis))); let older = Plan(prof, neutral, s, nil); prints[0].write(to: &s)
      precondition(!older.plain && Plan(prof, neutral, s, nil).plain)
      let stored = try J(parse: J.obj(s).text).object!; precondition(FilmPrint(settings: stored) == FilmPrint(text: prints[0].text), "settings survive storage")
      var touched = s; touched["ToneCurvePV2012Red"] = .arr([0, 255, 255, 0]); precondition(!Plan(prof, neutral, touched, nil).plain, "other edits win")
      var gone = s; gone[FilmPrint.key] = ""; precondition(!Plan(prof, neutral, gone, nil).plain)
      precondition(!xmp(s, nil).contains(FilmPrint.key))
      // CIELAB: one unit is about the smallest difference an eye can see side by side
      func lab(_ c: [Double]) -> [Double] { let f = [[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]].enumerated().map { (i, m) -> Double in let t = (m[0] * c[0] + m[1] * c[1] + m[2] * c[2]) / [0.9505, 1, 1.089][i]; return t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116 }; return [116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2])] }
      for look in FilmPrint.Look.allCases { for fine in [false, true] {
        var p = prints[0]; p.look = look; var t = s; p.write(to: &t); let plan = Plan(prof, neutral, t, nil, fine: fine), rim = p.v[1...3].map(Float.init); var photo = p.photo!, all: [Float] = [], spot = ""
        for i in 0..<9 { for j in -2...2 { for k in -2...2 { let g = 0.08 + 0.16 * Float(i); var d = [g + 0.05 * Float(j), g, g + 0.05 * Float(k)], want = [Float](repeating: 0, count: 3), got = want, px = (0..<3).map { rim[$0] * pow(10, -d[$0]) }
          nf_colour(&photo, &d, &want); plan.with { nr_render($0, &px, &got, 1) }; var out = [UInt8](repeating: 0, count: 3); nr_space(got, 1, Space.sRGB.matrix.map(Float.init), 0, 8, 3, &out)
          let x = lab(out.map { let v = Double($0) / 255; return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }), y = lab(want.map(Double.init)), e = Float(sqrt(zip(x, y).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }))
          if e > all.max() ?? 0 { spot = "density \(d), wanted \(want)" }; all.append(e) } } }
        all.sort(); let mean = all.reduce(0, +) / Float(all.count), most = all[all.count * 99 / 100], worst = all.last!
        print(String(format: "  look %d, %@: average colour error %.2f, 99 in 100 below %.2f, worst %.2f at ", look.rawValue, fine ? "files" : "screen", mean, most, worst) + spot)
        precondition(mean < (fine ? 0.5 : 1) && most < (fine ? 3 : 6), "the largest errors sit where a colour leaves the screen's range") } }
      let t1 = Date().timeIntervalSinceReferenceDate; for _ in 0..<20 { _ = Plan(prof, neutral, s, nil) }; print(String(format: "PASS Film Lab 2: %d film edges, %@, storage, fallback, tables (%.1f ms per change)", edges, prints[0].film, (Date().timeIntervalSinceReferenceDate - t1) * 50))
    }

    if let dumpDir = ProcessInfo.processInfo.environment["FILMLAB_DUMP"] {
      try FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true)
      // Simulate real workflow: crop inside the film frame (excluding the opaque negative holder)
      let isNeg2 = args[1].contains("-2")
      let cropObj: Obj = isNeg2
        ? ["CropLeft": 0.25, "CropTop": 0.07, "CropRight": 0.81, "CropBottom": 0.92]
        : ["CropLeft": 0.19, "CropTop": 0.09, "CropRight": 0.76, "CropBottom": 0.94]
      let croppedAnalysis = FilmLab.analyze(pic: pic, profile: prof, neutral: neutral, settings: cropObj)
      print(String(format: "  Cropped FilmLab analysis: %.2f D / %.1f stops", croppedAnalysis.densitySpan, croppedAnalysis.estimatedStops))
      for profile in [FilmLab.ToneProfile.standard, .cinematic, .punchy, .warm, .cool] {
        let r = FilmLab.Recipe(toneProfile: profile, analysis: croppedAnalysis)
        var s = cropObj
        s.merge(FilmLab.developSettings(for: r))
        let px = render(pic, Plan(prof, neutral, s, nil), box(s), size: (900, 900), space: .sRGB, stride: 3)
        var ppm = Data("P6\n\(px.w) \(px.h)\n255\n".utf8)
        ppm.append(px.a)
        try ppm.write(to: URL(fileURLWithPath: "\(dumpDir)/\(profile.rawValue.replacingOccurrences(of: " ", with: "_")).ppm"))
      }
      let rBW = FilmLab.Recipe(filmType: .bw, toneProfile: .standard, analysis: croppedAnalysis)
      var sBW = cropObj; sBW.merge(FilmLab.developSettings(for: rBW))
      let pxBW = render(pic, Plan(prof, neutral, sBW, nil), box(sBW), size: (900, 900), space: .sRGB, stride: 3)
      var ppmBW = Data("P6\n\(pxBW.w) \(pxBW.h)\n255\n".utf8)
      ppmBW.append(pxBW.a)
      try ppmBW.write(to: URL(fileURLWithPath: "\(dumpDir)/BW.ppm"))
    }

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
