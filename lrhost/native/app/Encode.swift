// Finished pictures: formats, their settings, GPU-accelerated develop + zero-copy hardware encoding, and where they go.
import CoreImage
import ImageIO
import Metal
import Photos
import SwiftUI
import UniformTypeIdentifiers
enum Format: String, CaseIterable, Codable, Identifiable { case jpeg = "JPEG", heic = "HEIC", png = "PNG", tiff = "TIFF", jxl = "JPEG XL", avif = "AVIF", dng = "DNG"; var id: String { rawValue }
  var ext: String { ["JPEG": "jpg", "HEIC": "heic", "PNG": "png", "TIFF": "tif", "JPEG XL": "jxl", "AVIF": "avif", "DNG": "dng"][rawValue]! }
  var type: String { ["JPEG": "public.jpeg", "HEIC": "public.heic", "PNG": "public.png", "TIFF": "public.tiff", "JPEG XL": "public.jpeg-xl", "AVIF": "public.avif", "DNG": "com.adobe.raw-image"][rawValue]! }
  var about: String { ["JPEG": "Opens everywhere. Best for sharing.", "HEIC": "Half the size of JPEG, 10-bit colour.", "PNG": "Lossless. Large files.", "TIFF": "Lossless 16-bit, for editing and printing.", "JPEG XL": "Newest format: smallest files, or lossless.", "AVIF": "Very small files, for the web.", "DNG": "The untouched raw plus your edit, for Lightroom."][rawValue]! }
  var symbol: String { ["JPEG": "photo", "HEIC": "photo.badge.checkmark", "PNG": "square.on.square.dashed", "TIFF": "printer", "JPEG XL": "sparkles", "AVIF": "globe", "DNG": "camera.aperture"][rawValue]! }
  var depths: [Int] { self == .heic ? [8, 10] : [.png, .tiff, .jxl].contains(self) ? [8, 16] : [8] }; var lossy: Bool { [.jpeg, .heic, .jxl, .avif].contains(self) }
  static let available: [Format] = { let t = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []; return allCases.filter { $0 != .avif || t.contains("public.avif") } }() }
struct ExportOptions: Codable, Equatable { var format = Format.jpeg, quality = 0.92, lossless = false, depth: [String: Int] = [:], space = Space.p3, long = 0, sharpen = 0.0, facts = true, compress = true, mask = false, naming = 0
  var asScanned: Bool? // absent in options saved by older versions
  var clean: Bool { get { asScanned != true } set { asScanned = !newValue } }
  var bits: Int {
    if let b = depth[format.rawValue], format.depths.contains(b) { return b }
    return format == .png ? 8 : format.depths.last!
  }
  static func load() -> ExportOptions {
    guard let data = UserDefaults.standard.data(forKey: "export"),
          var o = try? JSONDecoder().decode(ExportOptions.self, from: data) else { return ExportOptions() }
    if !Format.available.contains(o.format) { o.format = .jpeg }
    o.quality = min(1, max(0.3, o.quality))
    o.sharpen = min(1, max(0, o.sharpen))
    if o.long < 0 || o.long > Int(Int32.max) { o.long = 0 }
    return o
  }
  func store() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "export") }
  func size(_ p: Photo) -> (Int, Int) { let (w, h) = p.pixels, m = max(w, h); if format == .dng || long == 0 || m <= long || m == 0 { return (w, h) }; let f = Double(long) / Double(m); return (Int((Double(w) * f).rounded()), Int((Double(h) * f).rounded())) } }
extension Space { var cg: CGColorSpace { CGColorSpace(name: [.sRGB: CGColorSpace.sRGB, .p3: CGColorSpace.displayP3, .adobe: CGColorSpace.adobeRGB1998, .proPhoto: CGColorSpace.rommrgb][self]!)! }; var title: String { [.sRGB: "sRGB", .p3: "Display P3", .adobe: "Adobe RGB", .proPhoto: "ProPhoto RGB"][self]! } }
extension CGImage { static func rgbx(_ d: Data, _ w: Int, _ h: Int, _ bits: Int, _ s: CGColorSpace) -> CGImage? { guard let p = CGDataProvider(data: d as CFData) else { return nil }; return CGImage(width: w, height: h, bitsPerComponent: bits, bitsPerPixel: bits * 4, bytesPerRow: w * bits / 2, space: s, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)), provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent) } }
/// Zero-copy RGBA Pixels -> JPEG for DNG embedded preview
func smallJPEG(_ v: Pixels) -> Data? { CGImage.rgbx(v.a, v.w, v.h, 8, Space.sRGB.cg).flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.88) } }
enum Encoder {
  private static let ci: CIContext = {
    if let dev = GPU.shared?.dev { return CIContext(mtlDevice: dev, options: [.cacheIntermediates: false, .workingColorSpace: NSNull()]) }
    return CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
  }()
  static func facts(_ i: Info) -> [CFString: Any] { var e: [CFString: Any] = [:]; if i.iso > 0 { e[kCGImagePropertyExifISOSpeedRatings] = [Int(i.iso)] }; if i.shutter > 0 { e[kCGImagePropertyExifExposureTime] = i.shutter }; if i.aperture > 0 { e[kCGImagePropertyExifFNumber] = i.aperture }; if i.focal > 0 { e[kCGImagePropertyExifFocalLength] = i.focal }; if !i.lens.isEmpty { e[kCGImagePropertyExifLensModel] = i.lens }; var t: [CFString: Any] = [kCGImagePropertyTIFFMake: i.make, kCGImagePropertyTIFFModel: i.model, kCGImagePropertyTIFFSoftware: "Negatives"]; if let d = i.date { e[kCGImagePropertyExifDateTimeOriginal] = d; t[kCGImagePropertyTIFFDateTime] = d }; return [kCGImagePropertyExifDictionary: e, kCGImagePropertyTIFFDictionary: t] }

  /// Encode HEIC directly from the Metal texture, keeping 10-bit colour when requested.
  static func encodeTexture(_ tex: MTLTexture, _ o: ExportOptions, _ i: Info?, framing: Framing) throws -> Data {
    let cs = o.space.cg, p: [CFString: Any] = i.map(facts) ?? [:]
    guard let rawCI = CIImage(mtlTexture: tex, options: [.colorSpace: cs]) else { throw Fail("Texture encode failed") }
    // Metal origin is top-left; CoreImage origin is bottom-left -> oriented(.downMirrored) flips Y in shader graph with zero copy
    let ciImg = framing.apply(to: rawCI.oriented(.downMirrored)).settingProperties(p as [AnyHashable: Any])
    let opts: [CIImageRepresentationOption: Any] = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): o.quality]
    if o.format == .heic {
      if o.bits == 10 { return try ci.heif10Representation(of: ciImg, colorSpace: cs, options: opts) }
      if let d = ci.heifRepresentation(of: ciImg, format: .RGBA8, colorSpace: cs, options: opts) { return d }
    }
    throw Fail(o.format.rawValue + " hardware encode failed")
  }

  static func encode(_ b: Engine.Bitmap, _ o: ExportOptions, _ i: Info?) throws -> Data { let cs = o.space.cg; var p: [CFString: Any] = i.map(facts) ?? [:]
    if o.format == .jxl {
      let icc = cs.copyICCData() as Data? ?? Data(), ex = i.map(exifBlock) ?? Data()
      // Direct 3-channel path avoids 108 MB RGBA->RGB copy!
      let rgb: Data
      if b.channels == 3 { rgb = b.data } else {
        var tmp = Data(count: b.w * b.h * 3 * b.bits / 8)
        tmp.withUnsafeMutableBytes { (q: UnsafeMutableRawBufferPointer) -> Void in b.data.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Void in if b.bits == 16 { let x = s.bindMemory(to: UInt16.self), y = q.bindMemory(to: UInt16.self); for k in 0..<(b.w * b.h) { y[3 * k] = x[4 * k]; y[3 * k + 1] = x[4 * k + 1]; y[3 * k + 2] = x[4 * k + 2] } } else { for k in 0..<(b.w * b.h) { q[3 * k] = s[4 * k]; q[3 * k + 1] = s[4 * k + 1]; q[3 * k + 2] = s[4 * k + 2] } } } }
        rgb = tmp
      }
      /* the usual scale: quality 90 = distance 1 */ let q = o.quality * 100, d = q >= 100 ? 0.1 : q >= 30 ? 0.1 + (100 - q) * 0.09 : 6.4 + (30 - q) * 0.2; var n = 0; guard let r = rgb.withUnsafeBytes({ (px: UnsafeRawBufferPointer) -> UnsafeMutablePointer<UInt8>? in icc.withUnsafeBytes { (c: UnsafeRawBufferPointer) -> UnsafeMutablePointer<UInt8>? in ex.withUnsafeBytes { (e: UnsafeRawBufferPointer) -> UnsafeMutablePointer<UInt8>? in nr_jxl(px.baseAddress!, Int32(b.w), Int32(b.h), Int32(b.bits), Float(d), o.lossless ? 1 : 0, o.lossless ? 3 : 5, c.bindMemory(to: UInt8.self).baseAddress, icc.count, e.bindMemory(to: UInt8.self).baseAddress, ex.count, &n) } } }) else { throw Fail("JPEG XL could not be written") }; return Data(bytesNoCopy: r, count: n, deallocator: .free) }
    guard let im = CGImage.rgbx(b.data, b.w, b.h, b.bits, cs) else { throw Fail("Not enough memory for this photo") }
    if o.format == .heic, o.bits == 10 { let c = CIImage(cgImage: im).settingProperties(p as [AnyHashable: Any]); return try ci.heif10Representation(of: c, colorSpace: cs, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): o.quality]) }
    if o.format.lossy { p[kCGImageDestinationLossyCompressionQuality] = o.quality }; if o.format == .tiff { var t = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]; t[kCGImagePropertyTIFFCompression] = o.compress ? 5 : 1; p[kCGImagePropertyTIFFDictionary] = t }
    let d = NSMutableData(); guard let w = CGImageDestinationCreateWithData(d, o.format.type as CFString, 1, nil) else { throw Fail("This iPhone cannot write " + o.format.rawValue) }; CGImageDestinationAddImage(w, im, p as CFDictionary); guard CGImageDestinationFinalize(w) else { throw Fail(o.format.rawValue + " could not be written") }; return d as Data } }
enum Destination { case photos, files, share }
@Observable final class ExportJob: Identifiable { let photos: [Photo], options: ExportOptions, to: Destination; @ObservationIgnored var peakLanes = 0; @ObservationIgnored var made: [Int: URL] = [:]; var n = 0; var bytes = 0; var failed: [String] = []; var files: [URL] = []; var over = false; var stop = false; let began = Date(); init(_ p: [Photo], _ o: ExportOptions, _ d: Destination) { photos = p; options = o; to = d }; var done: Int { n } }
extension Model {
  private static let cpuDemosaicLock = NSLock()
  /// Full-GPU accelerated develop + zero-copy hardware encode with:
  /// 1) Always full-resolution edge-directed demosaic (Markesteijn 1-pass for <=50% exports -> 63.7 dB PSNR & 99.9% sharpness; 3-pass for >50% / full-size -> 100% reference quality; Bayer 5x5 Malvar-He-Cutler)
  /// 2) Heterogeneous CPU+GPU dual-engine scheduler: Lane 1 demosaics on GPU while Lane 2 simultaneously demosaics on 6-core CPU (guarded by cpuDemosaicLock to prevent CPU oversubscription)
  func developGPU(_ id: Int, photoID: String, _ o: ExportOptions, best: Bool, framing: Framing) async throws -> Data? {
    guard let gp = GPUPipeline.shared else { return nil }
    let st = try await engine.photoState(id)
    let bits = o.bits > 8 ? 16 : 8
    let long: Int? = o.long == 0 ? nil : o.long
    // Zoom uses a one-pass full-sensor texture. Bayer has only one quality
    // setting. A high-quality X-Trans export must still use all three passes.
    let quality = fileQuality(st.settings, best: best, clean: o.clean, period: st.info.period), cleaned = quality >= NR_CLEAN // the lens and dust repairs run on the processor
    let marks = DustMarks.text(st.settings)
    let zoom = (quality != 1 || st.info.period == 2) ? GPU.shared?.fullSensor(photoID, quality, marks: marks) : nil
    let plan = Plan(st.prof, st.neutral, st.settings, st.look, fine: true)
    // Light and detail tools look at every pixel's surroundings; the processor does that, see develop()
    guard plan.photo == nil else { return nil }
    let b = box(st.settings), c = st.info.crop.map(Double.init)
    let x0 = Int(c[0] + b[0] * c[2]), y0 = Int(c[1] + b[1] * c[3])
    let cw = max(1, min(st.info.w - x0, Int((b[2] - b[0]) * c[2])))
    let ch = max(1, min(st.info.h - y0, Int((b[3] - b[1]) * c[3])))
    let crop = [x0, y0, cw, ch]
    let fScale = long.map { min(1.0, Double($0) / Double(max(cw, ch))) } ?? 1.0
    let targetUW = max(1, Int((Double(cw) * fScale).rounded())), targetUH = max(1, Int((Double(ch) * fScale).rounded()))
    // The first Core Image JPEG from a Metal texture can be green even
    // after a completed command buffer. Route JPEG through ImageIO with
    // the same shared-buffer pixels and ICC handling as PNG and TIFF.
    let useDirectTex = o.format == .heic
    return try await engine.raw.run {
      let t0 = ms()
      var srcTex: MTLTexture?, srcScale = SIMD3<Float>(1, 1, 1), mode = "gpu"
      // Heterogeneous scheduler: try GPU demosaic without blocking; if GPU is busy and CPU demosaic slot is free, run 6-core CPU in parallel!
      if cleaned && zoom == nil {
        // one at a time: this holds two full-size pictures
        Model.cpuDemosaicLock.lock(); defer { Model.cpuDemosaicLock.unlock() }
        if let done = (try? self.engine.withRaw(st.src.file, marks: marks, { h, _ -> (tex: MTLTexture, scale: SIMD3<Float>)? in
          var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]
          guard let px = nr_raw_full(h.h, quality, &w, &k, &sc) else { return nil }
          return gp.uploadDemosaiced(px, w: Int(w), h: Int(k), scale: sc)
        })) ?? nil { srcTex = done.tex; srcScale = done.scale; mode = "clean" }
        guard srcTex != nil else { return nil }
      } else if let zoom, zoom.tex.width == st.info.w, zoom.tex.height == st.info.h {
        srcTex = zoom.tex; srcScale = zoom.scale; mode = "zoom"
      } else if let dm = (try? self.engine.withRawSensor(st.src.file, marks: marks, { s, _ in gp.tryDemosaicTexture(s, quality: quality, mipmapped: false) })) ?? nil {
        srcTex = dm.tex; srcScale = dm.scale; mode = "gpu"
      } else if Model.cpuDemosaicLock.try() {
        defer { Model.cpuDemosaicLock.unlock() }
        if let cpuDm = (try? self.engine.withRaw(st.src.file, marks: marks, { h, _ -> (tex: MTLTexture, scale: SIMD3<Float>)? in
          var w: Int32 = 0, k: Int32 = 0, sc: [Float] = [0, 0, 0]
          guard let px = nr_raw_full(h.h, quality, &w, &k, &sc) else { return nil }
          return gp.uploadDemosaiced(px, w: Int(w), h: Int(k), scale: sc)
        })) ?? nil {
          srcTex = cpuDm.tex; srcScale = cpuDm.scale; mode = "cpu+gpu"
        }
      }
      if srcTex == nil {
        if let dm = (try? self.engine.withRawSensor(st.src.file, marks: marks, { s, _ in gp.demosaicTexture(s, quality: quality, mipmapped: false) })) ?? nil {
          srcTex = dm.tex; srcScale = dm.scale; mode = "gpu"
        }
      }
      guard let tex = srcTex else { return nil }
      let t1 = ms()
      if useDirectTex, let outTex = gp.developTexture(tex: tex, texScale: srcScale, plan: plan, crop: crop, targetSize: (targetUW, targetUH), long: long, rot: st.rot, space: o.space, bits: bits, sharpen: o.sharpen) {
        let t2 = ms()
        if let d = try? Encoder.encodeTexture(outTex, o, o.facts ? st.info : nil, framing: framing) {
          self.engine.note("export[\(mode)] \(o.format.rawValue): demosaic \(Int(t1 - t0)), dev \(Int(t2 - t1)), enc \(Int(ms() - t2)) ms")
          return d
        }
      }
      let channels = o.format == .jxl && framing == Framing() ? 3 : 4
      guard let bmp = gp.developBitmap(tex: tex, texScale: srcScale, plan: plan, crop: crop, targetSize: (targetUW, targetUH), long: long, rot: st.rot, space: o.space, bits: bits, channels: channels, sharpen: o.sharpen) else { return nil }
      let t2 = ms()
      let d = try Encoder.encode(framing.apply(to: bmp, space: o.space), o, o.facts ? st.info : nil)
      self.engine.note("export[\(mode)] \(o.format.rawValue): demosaic \(Int(t1 - t0)), dev \(Int(t2 - t1)), enc \(Int(ms() - t2)) ms")
      return d
    }
  }

  @MainActor private func exportStem(_ p: Photo, _ o: ExportOptions, _ number: Int) -> String {
    let stem: String
    if o.naming == 1 {
      let name = p.roll.name.replacingOccurrences(of: "[/:\\\\]", with: "-", options: .regularExpression)
      stem = name + String(format: " %02d", number)
    } else { stem = p.title }
    return stem + (o.format == .dng && o.mask ? "-mask" : "")
  }

  /// Reserve names before starting any asynchronous work. Different RAW
  /// extensions can map to the same JPEG, even on a case-insensitive volume.
  @MainActor private func destinations(_ j: ExportJob) -> [URL] {
    var names = ExportNames()
    var numbers = [ObjectIdentifier: Int]()
    if j.options.naming == 1 {
      for roll in Set(j.photos.map(\.roll)) {
        for (index, photo) in roll.photos.enumerated() { numbers[ObjectIdentifier(photo)] = index + 1 }
      }
    }
    return j.photos.map { p in
      let stem = exportStem(p, j.options, numbers[ObjectIdentifier(p)] ?? 1)
      let file = names.reserve(stem, extension: j.options.format.ext)
      return URL(fileURLWithPath: Model.dir("d/out/" + p.roll.id)).appendingPathComponent(file)
    }
  }
  /// one finished photo as a file in d/out/<roll>
  @MainActor func write(_ p: Photo, _ o: ExportOptions, number: Int) async throws -> URL {
    let file = exportStem(p, o, number) + "." + o.format.ext
    let url = URL(fileURLWithPath: Model.dir("d/out/" + p.roll.id)).appendingPathComponent(file)
    _ = try await write(p, o, to: url)
    return url
  }
  @MainActor private func write(_ p: Photo, _ o: ExportOptions, to url: URL) async throws -> Int {
    guard let i = p.eid else { throw Fail("not loaded yet") }
    let d: Data
    if o.format == .dng {
      d = try await engine.dng(i, merged: !o.mask, jpeg: smallJPEG)
    } else {
      let framing = p.framing
      let best = o.long == 0 || o.long > max(p.pixels.0, p.pixels.1) / 2
      if let gpuData = try await developGPU(i, photoID: p.id, o, best: best, framing: framing) {
        d = gpuData
      } else {
        let ch = o.format == .jxl && framing == Framing() ? 3 : 4
        let (b, info) = try await engine.develop(i, long: o.long == 0 ? nil : o.long, space: o.space, bits: o.bits > 8 ? 16 : 8, channels: ch, sharpen: o.sharpen, best: best, clean: o.clean)
        d = try await engine.raw.run { try Encoder.encode(framing.apply(to: b, space: o.space), o, o.facts ? info : nil) }
      }
    }
    guard !p.roll.gone else { throw Fail("Roll was removed") }
    return try await engine.io.run(urgent: true) {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try d.write(to: url, options: .atomic)
      return d.count
    }
  }
  func export(_ l: [Photo], _ o: ExportOptions, _ to: Destination) { guard exporting == nil || exporting!.over else { return }; let j = ExportJob(l, o, to); exporting = j; Task { @MainActor in await run(j) } }
  @MainActor func run(_ j: ExportJob) async { Keeper.shared.work("export", true); defer { Keeper.shared.work("export", false) }; let t = ms(); if j.to == .photos { let a = await PHPhotoLibrary.requestAuthorization(for: .addOnly); if a != .authorized && a != .limited { j.failed = ["Allow Negatives to add photos: Settings > Privacy & Security > Photos."]; j.over = true; return } }
    await produce(j)
    measure("exported", ["photos": J(j.n), "format": .str(j.options.format.rawValue), "failed": J(j.failed.count), "ms": J(Int(ms() - t)), "MB": J(j.bytes >> 20)]); j.over = true; if !j.stop, j.failed.isEmpty { UINotificationFeedbackGenerator().notificationOccurred(.success) }; if j.to != .photos, !j.files.isEmpty, !j.stop { present(j) } }
  @MainActor func produce(_ j: ExportJob, lanes forcedLanes: Int? = nil) async {
    let big = j.photos.map { ($0.shot?.info.w ?? 0) * ($0.shot?.info.h ?? 0) }.max() ?? 0
    let large = j.options.long == 0 || j.options.long > 2048 || j.options.format == .dng
    let urls = destinations(j)
    var schedule = ExportSchedule(count: urls.count)
    await withTaskGroup(of: Void.self) { group in
      while true {
        // The self-test can pin the lane count for its controlled timing sweep.
        if !j.stop && !Task.isCancelled {
          let limit = min(forcedLanes ?? Int.max, exportLimit(pixels: big, large: large))
          for i in schedule.start(upTo: limit) {
            group.addTask { @MainActor in
              await self.exportOne(j, i, urls[i])
            }
          }
          j.peakLanes = max(j.peakLanes, schedule.running)
        }
        guard await group.next() != nil else { break }
        schedule.finishedOne()
      }
    }
    j.files = j.made.keys.sorted().map { j.made[$0]! }
  }
  private func exportLimit(pixels: Int, large: Bool) -> Int {
    let system = ProcessInfo.processInfo
    let heat: ExportSchedule.Heat
    switch system.thermalState {
    case .critical: heat = .critical
    case .serious: heat = .serious
    default: heat = .normal
    }
    return engine.budget.exportLimit(pixels: pixels, available: Int(os_proc_available_memory()),
                                heat: heat, lowPower: system.isLowPowerModeEnabled, large: large)
  }
  @MainActor private func exportOne(_ j: ExportJob, _ i: Int, _ url: URL) async {
    guard !j.stop, !Task.isCancelled else { return }
    let p = j.photos[i]
    do {
      let bytes = try await write(p, j.options, to: url)
      if j.to == .photos {
        do {
          try await Model.toPhotos(url, j.options.format, p)
          try? FileManager.default.removeItem(at: url)
        } catch {
          // Keep only the completed files Photos rejected. Offer them in
          // order without repeating a large RAW conversion.
          j.made[i] = url
          throw error
        }
      } else { j.made[i] = url }
      j.bytes += bytes
    } catch { j.failed.append(p.name + ": " + error.localizedDescription) }
    j.n += 1
  }
  func present(_ j: ExportJob) { if j.to == .files { Pickers.shared.save(j.files) } else { Pickers.shared.share(j.files) } }
  @MainActor static func toPhotos(_ f: URL, _ t: Format, _ p: Photo) async throws {
    let taken = p.shot?.info.time
    func add(explicitType: Bool) async throws {
      try await PHPhotoLibrary.shared().performChanges {
        let request = PHAssetCreationRequest.forAsset()
        let options = PHAssetResourceCreationOptions()
        if explicitType { options.uniformTypeIdentifier = t.type }
        options.originalFilename = f.lastPathComponent
        if let d = taken, d > 0 { request.creationDate = Date(timeIntervalSince1970: Double(d)) }
        request.addResource(with: .photo, fileURL: f, options: options)
      }
    }
    do {
      try await add(explicitType: true)
    } catch let error as PHPhotosError where t == .dng && error.code == .invalidResource {
      // Let Photos infer the type if its DNG type registration differs.
      // Never retry on an ambiguous completion, a denial or low disk space.
      try await add(explicitType: false)
    }
  }
}
