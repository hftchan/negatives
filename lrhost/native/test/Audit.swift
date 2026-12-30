// Build with test/build.sh audit. Pass a sample RAW, then optionally a host URL
// and the expected number of camera profiles. Only a private temp cache is used.
import Foundation
// optimised builds drop the message and line of the standard one
func precondition(_ ok: @autoclosure () throws -> Bool, _ what: String = "", line: Int = #line) rethrows { if try !ok() { print("FAIL line \(line) \(what)"); fflush(stdout); exit(1) } }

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
      let newer = shared + " 0.4 -0.5 0.1 -0.2 0.25"; precondition(FilmPrint(text: newer)?.text == newer && FilmPrint(text: newer)![.highlightTint] == -0.2 && FilmPrint(text: shared + " 0 0 0 0 0")?.text == shared && FilmPrint(text: shared + " 0") == nil, "the newest sliders")
      for (index, bad) in [(0, "5"), (0, "2.5"), (1, "0"), (12, "-1"), (12, "6"), (13, "0.5"), (14, "2"), (15, "20"), (17, "0"), (18, "NaN")] {
        var fields = shared.components(separatedBy: " ")
        fields[index] = bad
        precondition(FilmPrint(text: fields.joined(separator: " ")) == nil, "invalid print field \(index)")
      }
      let (prints, films) = filmPrints([(scan, 1), (scan, 1), (scan, 0)])
      precondition(prints.count == 3 && films == [0, 0, 1], "another camera is another film")
      precondition(prints[0].v[0] == 4 && !prints[0].old && FilmPrint(text: shared)!.v[0] == 1, "recipe versions")
      // an edit from an earlier version keeps its colours until it is moved over, and then keeps its sliders
      do {
        var two = FilmPrint(text: "2" + prints[0].text.dropFirst())!; precondition(two.old && two.v[0] == 2); two[.light] = 0.5; two[.warmth] = 0.25; let before = two.bake(9)!.lut; var now = two; now.renew(); precondition(!now.old && now[.light] == 0.75 && now[.warmth] == 0.25 && zip(now.v[1...12], two.v[1...12]).allSatisfy { abs($0 - $1) < 1e-6 } && now.bake(9)!.lut != before, "move to the new colours")
        var kept = two; kept[.light] = 0.3; kept.renew(); precondition(abs(kept[.light] - 0.3) < 1e-6); var copy = two; copy.copyLook(from: prints[0]); precondition(!copy.old); copy = prints[0]; copy.copyLook(from: two); precondition(!copy.old)
      }
      // dark things keep their colour: a deep red and a deep blue on Gold, five stops under a white wall, may not turn brown or grey
      do {
        var p = FilmPrint(text: "3 0.41 0.31 0.12 0 1 0 0 1 0 0 0 4 0 0 0 0.45 1 0 0 0 0 0 0 0 0 0 0 0 0 0")!.photo!, o = [Float](repeating: 0, count: 3)
        nf_colour(&p, [0.20, 0.06, 0.06], &o); precondition(o[0] > 2.5 * o[1] && o[0] > 2.5 * o[2], "dark red \(o)"); nf_colour(&p, [0.05, 0.08, 0.20], &o); precondition(o[2] > 2 * o[0] && o[2] > 1.5 * o[1], "dark blue \(o)")
      }
      var q = prints[0]; q.look = .kodak; q[.warmth] = 0.25; q[.exposure] = -0.5
      let again = FilmPrint(text: q.text)!; precondition(again.text == q.text && again.look == .kodak && abs(again[.warmth] - 0.25) < 1e-6)
      var other = prints[1]; other.copyLook(from: q); precondition(other[.exposure] == -0.5 && other.look == .kodak && other.v[1...3] == prints[1].v[1...3] && other.v[16] == prints[1].v[16])
      q.reset(); precondition(q.text == prints[0].text)
      var repaired = q
      repaired[.dust] = 1; repaired[.fringe] = -1; repaired[.chroma] = 0.6; repaired[.grain] = 0.15
      repaired.style(2); repaired.write(to: &wire)
      precondition(FilmPrint(settings: wire)?.text == repaired.text)
      let fx = NR_DUST + 60 * NR_CHROMA_STEP + 15 * NR_GRAIN_STEP
      precondition(fileQuality(wire, best: true, clean: true) == NR_FILM + 70 + fx + NR_TEXTURE)
      precondition(fileQuality(wire, best: false, clean: false, period: 2) == NR_FILM + 70 + fx + NR_BAYER_FIX)
      // the same text as Film.kt
      let darkroom = "1;tone=2;curve=0.0000,0.0700,0.2500,0.1900,1.0000,1.0000;blue=0.0000,0.0000,0.5000,0.4600,1.0000,1.0000;mix=0,0,0,0.12,-0.3,0,0,0,0,0,0,0,0,0,0,-0.25,0.4,-0.1,0,0,0,0,0,0;vibrance=0.35;middle=0.62;clarity=-0.2;radius=5;even=1;light=1,0.4123,0.5,0.2,0.3,0.6,0.75,0,-0.1;light=2,0.5,0,0.5,1.02,0.6,-0.5,0,0"
      precondition(PrintTools(text: darkroom).text == darkroom && PrintTools(text: "1;later=3,4;sharp=0.5").sharp == 0.5 && PrintTools(text: "1;curve=0,x") == PrintTools())
      let dust = "1 0.25000 0.50000 0.25000 0.50000 0.002500 0.10000 0.20000 0.30000 0.40000 0.001000"; var spotty = wire; DustMarks().write(to: &spotty); precondition(spotty[DustMarks.key] == nil)
      spotty[DustMarks.key] = .str(dust); var pointed = DustMarks(spotty)
      precondition(pointed.text == dust && pointed.hit(0.2, 0.3, tall: 2 / 3.0) == 1 && pointed.hit(0.251, 0.5, tall: 2 / 3.0) == 0 && pointed.hit(0.2, 0.31, tall: 2 / 3.0) == nil && !xmp(spotty, nil).contains(DustMarks.key))
      pointed.list = []; pointed.write(to: &spotty); precondition(DustMarks.text(spotty) == "" && spotty[DustMarks.key] != nil && DustMarks(["NegativesDust": "1 0.5 0.5 0.5 0.5 0.01 2 0 0 0 0.1 1 1"]).list.count == 1)
      let (same, _) = filmPrints([(scan, 1), (scan, 1), (scan, 0)]); precondition(same == prints, "the same film gives the same result")
      // styles, the user's own styles, and matching another photo
      precondition(FilmPrint.styles(bw: false) == ["Natural", "Soft", "Punchy", "Matte", "Cinema", "Golden", "Airy", "Film", "Rich", "Flat", "NLP-like"] && FilmPrint.styles(bw: true).contains("Sepia"))
      var styled = FilmPrint(text: newer)!; styled.style(4); precondition(styled.look == .kodak && styled[.exposure] == -0.5 && styled[.shadowWarmth] == -0.5 && styled[.leaves] == 0 && zip(styled.v[1...12], FilmPrint(text: newer)!.v[1...12]).allSatisfy { abs($0 - $1) < 1e-6 }, "a style")
      let own = try JSONDecoder().decode(SliderPreset.self, from: JSONEncoder().encode(styled.preset(named: "Mine"))); var worn = prints[1]; worn.apply(own); precondition(own.isFilmStyle && !preset.isFilmStyle && worn.look == .kodak && worn[.lookLess] == styled[.lookLess] && worn[.exposure] == 0 && worn[.light] == 0.75 && worn.v[16] == prints[1].v[16], "the user's own style")
      styled.style(0); styled[.exposure] = 0; styled.detail = FilmPrint.usualDetail; precondition(styled.text.split(separator: " ").count == 31)
      var near = prints[1]; near[.warmth] = 0.125; var like = near; like[.exposure] = 0.75; precondition(near.match(like) && near[.exposure] == like[.exposure] && near.v[1...3] == prints[1].v[1...3]); var far = prints[2]; precondition(!far.match(like) && far.v[4...12] == prints[2].v[4...12] && far.v[16] == prints[2].v[16] && far[.warmth] == like[.warmth], "match")
      var toned = prints[1]; toned.bw = false; toned[.warmth] = 0.5; toned.bw = true; precondition(toned[.warmth] == 0); toned.style(4); let sepia = toned.bake(9)!.lut, plainBW = { var p = toned; p.style(0); return p.bake(9)!.lut }(); let greys = (1..<8).map { 3 * ($0 * 81 + $0 * 9 + $0) }; precondition(greys.allSatisfy { abs(plainBW[$0] - plainBW[$0 + 2]) < 1e-3 } && greys.contains { sepia[$0] > sepia[$0 + 2] + 0.02 }, "toning")
      print("PASS Film Lab 2 styles, own styles, match, toning")
      // Scan Detail: which way full-size colour is made, flat colour exact whatever the pattern's place, uneven pixels evened, and the whole file goes through
      var asked = FULL; prints[0].write(to: &asked); precondition(rawQuality(asked, best: true) == NR_FILM + 70 + NR_TEXTURE && rawQuality(FULL, best: true) == 1 && rawQuality(FULL, best: false) == 0)
      var sharp = prints[0]; sharp.detail = 100; precondition(sharp.detail == 100); sharp.style(2); precondition(abs(sharp.detail - 100) < 1e-3, "a style leaves the detail"); sharp.detail = 0; precondition(sharp.detail == 0); var dim = prints[0].v; dim[1] = 0.2125; dim[2] = 0.2; dim[3] = 0.1; precondition(abs(FilmPrint(text: dim.map { String($0) }.joined(separator: " "))!.room - 2) < 1e-5, "exposure tip")
      try filmDetail(args[1])
      // a film learned from a whole roll is remembered for a single photo of it; another camera, or too few photos, is not
      let whole = filmPrints([(NFScan, Int32)](repeating: (scan, 1), count: 9)).prints, library = whole.map(\.text), known = FilmPrint.films(library + [q.text])
      if whole[0].bw {
        precondition(known.isEmpty && whole.allSatisfy { $0.bw }, "monochrome excluded from colour calibration")
      } else {
      precondition(known.count == 1 && known[0].v[4...9] == FilmPrint(text: library[0])!.v[4...9] && FilmPrint.films(Array(library.prefix(7))).isEmpty)
      let alone = filmPrints([(scan, 1)]).prints[0], helped = filmPrints([(scan, 1)], known: known).prints[0]
      func off(_ a: FilmPrint) -> Double { zip(a.v[4...9], whole[0].v[4...9]).map { abs($0 - $1) }.max()! }
      if !(off(helped) < off(alone)) { print("film memory: edges \(edges), whole \(whole[0].text), alone \(alone.text), helped \(helped.text)"); fflush(stdout) }
      precondition(edges == 0 || off(helped) < off(alone), "film memory"); precondition(filmPrints([(scan, 0)], known: known).prints[0] == filmPrints([(scan, 0)]).prints[0])
      print(String(format: "PASS film memory: %.3f from the whole roll instead of %.3f", off(helped), off(alone)))
      }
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
        precondition(mean < (fine ? 0.5 : 1) && most < (fine ? 3 : 6), "the largest errors sit where a colour leaves the screen's range: \(p.text)") } }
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


/// c/xfilm.c on made-up sensors and on a real file
func filmDetail(_ path: String) throws {
  let base: [[UInt8]] = [[1, 2, 1, 1, 0, 1], [0, 1, 0, 2, 1, 2], [1, 2, 1, 1, 0, 1], [1, 0, 1, 1, 2, 1], [2, 1, 2, 0, 1, 0], [1, 0, 1, 1, 2, 1]]
  let level: [Float] = [5000, 3000, 900], W = 150, H = 100; var made = 0
  for (dy, dx) in [(0, 0), (1, 4), (3, 2), (5, 5)] {
    var s = NRSensor(); s.pitch = 160; s.w = Int32(W); s.h = Int32(H); s.period = 6; s.white = 16383; s.mul = (1, 1, 1); s.scale = (1, 1, 1); let c = { (y: Int, x: Int) -> Int in Int(base[(y + dy) % 6][(x + dx) % 6]) }
    withUnsafeMutableBytes(of: &s.cfa) { for i in 0..<36 { $0[i] = UInt8(c(i / 6, i % 6)) } }; withUnsafeMutableBytes(of: &s.black) { let b = $0.bindMemory(to: UInt32.self); for i in 0..<36 { b[i] = 1022 } }
    var raw = [UInt16](repeating: 0, count: 160 * H); for y in 0..<H { for x in 0..<160 { raw[y * 160 + x] = x < W ? UInt16(1022 + level[c(y, x)]) : 65535 } }  // the columns after the picture must never be used
    var out = [UInt16](repeating: 0, count: W * H * 4); let ok = raw.withUnsafeBufferPointer { p -> Int32 in s.raw = p.baseAddress; return nr_xfilm(&s, 1, &out) }
    precondition(ok == 1, "the pattern is known"); for i in 0..<(W * H) { for k in 0..<3 { precondition(abs(Float(out[4 * i + k]) - level[k]) <= 1, "flat colour, place \(i) colour \(k): \(out[4 * i + k])") } }; made += 1
  }
  // a night photo: film that got no light must print dark, but not as a hole
  var night = [Float](repeating: 0.01, count: Int(NF_GRID) * 3); for i in 0..<(Int(NF_GRID) / 8 * 3) { night[i] = 0.6 }; var p = NFPhoto(); p.rim = (1, 1, 1); p.axis = (0, 1, 0, 0, 1, 0); p.model = 3; p.range = 1; nf_expose(&night, &p); var zero: [Float] = [0, 0, 0], ink = zero; nf_colour(&p, &zero, &ink); let nightBlack = 255 * (ink[1] <= 0.0031308 ? 12.92 * ink[1] : 1.055 * pow(ink[1], 1 / 2.4) - 0.055)
  precondition(nightBlack > 1 && nightBlack < 15, "clear film in a night photo prints at \(nightBlack) of 255")
  // greens that stand alone read 1.5 % high, as on a real sensor
  var s = NRSensor(); let w = 1200, h = 900; s.pitch = Int32(w); s.w = Int32(w); s.h = Int32(h); s.period = 6; s.white = 16383; s.mul = (1, 1, 1); withUnsafeMutableBytes(of: &s.cfa) { for i in 0..<36 { $0[i] = base[i / 6][i % 6] } }
  var raw = [UInt16](repeating: 0, count: w * h), seed: UInt32 = 7; for y in 0..<h { for x in 0..<w { seed = seed &* 1664525 &+ 1013904223; let k = base[y % 6][x % 6], alone = k == 1 && base[y % 6][(x + 1) % 6] != 1 && base[y % 6][(x + 5) % 6] != 1 && base[(y + 1) % 6][x % 6] != 1 && base[(y + 5) % 6][x % 6] != 1; raw[y * w + x] = UInt16(level[Int(k)] * (alone ? 1.015 : 1) * (1 + 0.06 * (Float(seed >> 16) / 65536 - 0.5))) } }
  var gain = [Float](repeating: 1, count: 144), weights = [Float](repeating: 0, count: 10584); let ok = raw.withUnsafeBufferPointer { p -> Int32 in s.raw = p.baseAddress; return nr_xfilm_setup(&s, &weights, &gain) }; let lo = gain.min()!, hi = gain.max()!
  precondition(ok == 1 && lo < 0.992 && lo > 0.984 && hi < 1.008, "evening: \(lo) \(hi)")
  // one faulty pixel, and one real speck that the lens has spread over its neighbours
  let faulty = 300 * w + 500, speck = (600, 700); raw[faulty] = raw[faulty] * 3; for y in -2...2 { for x in -2...2 { let i = (speck.0 + y) * w + speck.1 + x; raw[i] = UInt16(Float(raw[i]) * (1 + 1.5 * exp(-Float(x * x + y * y) / 2))) } }
  var at = [Int32](repeating: 0, count: 16), good = [UInt16](repeating: 0, count: 16); let found = raw.withUnsafeBufferPointer { p -> Int32 in s.raw = p.baseAddress; return nr_hot(&s, &at, &good, 16) }
  precondition(found == 1 && Int(at[0]) == faulty && abs(Float(good[0]) / Float(raw[faulty]) * 3 - 1) < 0.08, "faulty pixels: \(found) at \(at[0]), \(good[0])")
  // More defects than available output slots. Never write past the cap or report a row twice.
  raw[500 * w + 500] = 0
  at[1] = -1
  let limited = raw.withUnsafeBufferPointer { p -> Int32 in s.raw = p.baseAddress; return nr_hot(&s, &at, &good, 1) }
  precondition(limited == 1 && Int(at[0]) == faulty && at[1] == -1, "faulty pixel cap")
  let both = raw.withUnsafeBufferPointer { p -> Int32 in s.raw = p.baseAddress; return nr_hot(&s, &at, &good, 16) }
  precondition(both == 2 && Int(at[1]) == 500 * w + 500 && good[1] > 0, "dead pixel correction")
  var json = [CChar](repeating: 0, count: 4096); guard let r = nr_raw_open(path, &json, 4096) else { throw Fail("open") }; defer { nr_raw_close(r) }
  var a: Int32 = 0, b: Int32 = 0, sc: [Float] = [0, 0, 0]; let t0 = Date(); guard let film = nr_raw_full(r, NR_FILM + 70, &a, &b, &sc) else { throw Fail("film") }; let t1 = Date(), n = Int(a) * Int(b); var mean = [0.0, 0, 0]; for i in 0..<n { for k in 0..<3 { mean[k] += Double(film[4 * i + k]) } }
  var q = NRSensor(); precondition(nr_raw_sensor(r, &q) == 1); var plain = [0.0, 0, 0], count = [0.0, 0, 0]; let cfa = withUnsafeBytes(of: q.cfa) { Array($0) }, black = withUnsafeBytes(of: q.black) { Array($0.bindMemory(to: UInt32.self)) }, mul = [q.mul.0, q.mul.1, q.mul.2].map(Double.init)
  for y in 0..<Int(b) { let row = q.raw + y * Int(q.pitch); for x in 0..<Int(a) { let k = y % 6 * 6 + x % 6, c = Int(cfa[k]); plain[c] += (Double(row[x]) - Double(black[k])) * mul[c]; count[c] += 1 } }
  for k in 0..<3 { let off = mean[k] / Double(n) / (plain[k] / count[k]) - 1; precondition(abs(off) < 0.001, "the average must be the sensor's own: colour \(k) off by \(off)") }
  print(String(format: "PASS Scan Detail: %d pattern places, evening %.3f to %.3f, average exactly the sensor's, %.1f s", made, lo, hi, t1.timeIntervalSince(t0)))
  // the clean-up for finished files: small changes only, and the plain picture comes back when it is asked for
  let t2 = Date(); guard let tidy = nr_raw_full(r, NR_FILM + 70 + NR_CLEAN, &a, &b, &sc) else { throw Fail("clean") }; var after = [0.0, 0, 0]; for i in 0..<n { for k in 0..<3 { after[k] += Double(tidy[4 * i + k]) } }; let t3 = Date()
  for k in 0..<3 { precondition(abs(after[k] / mean[k] - 1) < 0.002, "clean-up changed colour \(k): \(after[k] / mean[k])") }
  guard let again = nr_raw_full(r, NR_FILM + 70, &a, &b, &sc) else { throw Fail("film") }; var back = 0.0; for i in 0..<n { back += Double(again[4 * i + 1]) }; precondition(back == mean[1], "plain picture after a clean one")
  print(String(format: "PASS clean-up of finished files: average within 0.2%%, %.1f s with colour", t3.timeIntervalSince(t2)))
  try checkDngCalibration(r, q)
}

// Exercise the real native compressor on a calibrated sensor. A local
// maximum acts as a reproducible hot pixel. No source file is modified.
private func checkDngCalibration(_ r: OpaquePointer, _ sensor: NRSensor) throws {
  let width = Int(sensor.w), height = Int(sensor.h), pitch = Int(sensor.pitch)
  guard let samples = sensor.raw, width > 12, height > 12 else { throw Fail("missing sensor") }
  func pack() throws -> ([UInt32], Data) {
    var tiles: UnsafeMutablePointer<UInt32>?, count: Int32 = 0, size = 0
    guard let data = nr_raw_pack(r, 512, 512, &tiles, &count, &size), let tiles else { throw Fail("DNG packing") }
    defer { free(tiles) }
    let sizes = Array(UnsafeBufferPointer(start: tiles, count: Int(count)))
    precondition(sizes.reduce(0) { $0 + Int($1) } == size)
    return (sizes, Data(bytesNoCopy: data, count: size, deallocator: .free))
  }
  for y in 6..<(height - 6) {
    for x in 6..<(width - 6) {
      let i = y * pitch + x, v = samples[i]
      if v <= samples[i-6] || v <= samples[i+6] || v <= samples[i-6*pitch] || v <= samples[i+6*pitch] { continue }
      let original = try pack()
      var hits: Int32 = 0
      let cal = "NRCAL 2 \(width) \(height)\nH \(x) \(y) 1\n"
      precondition(nr_raw_calibrate(r, cal, nil, &hits) == 1 && hits == 1 && samples[i] != v)
      let fixed = samples[i], after = try pack()
      precondition(original.0 == after.0 && original.1 == after.1, "calibration leaked into the DNG")
      precondition(samples[i] == fixed, "DNG export modified the editor's sensor")
      // dust and hairs the user pointed at: on top of that, undone exactly, and not in the DNG either
      let spot = Int(sensor.crop.1) + Int(sensor.crop.3) / 2, row = spot * pitch + Int(sensor.crop.0) + Int(sensor.crop.2) / 4
      let was = Data(bytes: samples - (sensor.base_offset / 2), count: sensor.base_bytes)
      var marks = DustMarks(); marks.list = [.init(x: 0.25, y: 0.5, x2: 0.25, y2: 0.5, r: 0.0025), .init(x: 0.1, y: 0.2, x2: 0.3, y2: 0.4, r: 0.001)]
      precondition(nr_raw_marks(r, marks.text) == 2, "two marks")
      precondition((row - 5...row + 5).contains { samples[$0] != was.withUnsafeBytes { $0.bindMemory(to: UInt16.self) }[sensor.base_offset / 2 + $0] }, "the spot was filled")
      let healed = try pack()
      precondition(original.0 == healed.0 && original.1 == healed.1, "marks leaked into the DNG")
      precondition(nr_raw_marks(r, "") == 0 && was == Data(bytes: samples - (sensor.base_offset / 2), count: sensor.base_bytes), "the scan comes back exactly")
      print("PASS DNG preserves original sensor tiles while the preview retains the correction; dust and hairs come and go")
      return
    }
  }
  throw Fail("no local maximum to test sensor calibration")

}
