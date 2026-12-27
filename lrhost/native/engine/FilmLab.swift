// Clean-room photographic negative development engine (Beer-Lambert optical density + RA-4 print sensitometry).
// Converts camera-scanned colour (C-41) and B&W film negatives into standard Lightroom-compatible RGB cubic spline curves
// that render natively at 120 Hz on Metal and export cleanly to JPEG, HEIC, PNG, 16-bit TIFF, JXL, AVIF and Lightroom DNG.
import Foundation

enum ConversionEngine: String, CaseIterable, Codable, Identifiable {
  case builtin = "Built-in Film Lab"
  case plugin = "Negative Lab Pro"
  var id: String { rawValue }
}

enum FilmLab {
  enum FilmType: String, CaseIterable, Codable, Identifiable {
    case color = "Color (C-41)"
    case bw = "Black & White"
    var id: String { rawValue }
  }

  enum ToneProfile: String, CaseIterable, Codable, Identifiable {
    case standard = "Standard"
    case cinematic = "Cinematic"
    case punchy = "Punchy"
    case warm = "Warm Lab"
    case cool = "Cool Lab"
    case linear = "Linear"
    var id: String { rawValue }
  }

  /// Measured optical density percentiles of a scanned negative (in sRGB-encoded ProPhoto pre-curve space).
  /// Quantiles are stored from darkest negative pixels (highlights, q=0) to brightest negative pixels (film base/shadows, q=1).
  struct Analysis: Codable, Equatable {
    static let quantiles: [Double] = [
      0.0005, 0.001, 0.002, 0.004, 0.007, 0.01, 0.02, 0.05,
      0.10, 0.20, 0.35, 0.50, 0.65, 0.80, 0.90, 0.95,
      0.98, 0.99, 0.993, 0.996, 0.998, 0.999, 0.9995
    ]
    /// 3 channels (R, G, B), each with quantiles.count optical density values D = -log10(T).
    /// Note: smaller q => lower transmission T => HIGHER optical density D (scene highlights).
    /// larger q => higher transmission T => LOWER optical density D (film base / scene shadows).
    let density: [[Double]]
    /// Average density span across RGB channels (approx D_max - D_min).
    var densitySpan: Double {
      guard density.count == 3 else { return 0 }
      let spans = (0..<3).map { max(0.05, density(channel: $0, q: 0.004) - density(channel: $0, q: 0.996)) }
      return spans.reduce(0, +) / 3.0
    }
    /// Approximate photographic dynamic range in stops (assuming typical C-41 gamma ~ 0.62 -> ~0.186 D/stop).
    var estimatedStops: Double { densitySpan / 0.186 }

    func density(channel c: Int, q: Double) -> Double {
      let qs = Analysis.quantiles
      let vals = density[c]
      guard vals.count == qs.count else { return 0.5 }
      let qq = min(qs.last!, max(qs.first!, q))
      if qq <= qs[0] { return vals[0] }
      if qq >= qs[qs.count - 1] { return vals[vals.count - 1] }
      var hi = 1
      while hi < qs.count - 1 && qs[hi] < qq { hi += 1 }
      let lo = hi - 1
      let t = (qq - qs[lo]) / max(1e-9, qs[hi] - qs[lo])
      return vals[lo] + (vals[hi] - vals[lo]) * t
    }
  }

  /// Complete non-destructive recipe for one photo.
  struct Recipe: Codable, Equatable {
    var filmType: FilmType = .color
    var toneProfile: ToneProfile = .standard
    var borderBuffer: Double = 6.0      // % inset from crop edges during analysis (0..25)
    var autoColor: Double = 78.0        // % midtone dye-gamma neutrality correction (0..100)
    var whiteClip: Double = 0.0         // -50..+50 (higher clips highlights tighter, lower adds headroom)
    var blackClip: Double = 0.0         // -50..+50 (higher deepens shadows, lower lifts film base)
    var brightness: Double = 0.0        // -100..+100 (enlarger exposure in stops)
    var contrast: Double = 0.0          // -100..+100 (paper grade / gamma)
    var highlights: Double = 0.0        // -100..+100
    var shadows: Double = 0.0           // -100..+100
    var whites: Double = 0.0            // -100..+100
    var blacks: Double = 0.0            // -100..+100
    var warmth: Double = 0.0            // -100..+100 (blue <-> yellow dichroic filter)
    var tint: Double = 0.0              // -100..+100 (green <-> magenta dichroic filter)
    var shadowWarmth: Double = 0.0      // -50..+50
    var shadowTint: Double = 0.0        // -50..+50
    var midWarmth: Double = 0.0         // -50..+50
    var midTint: Double = 0.0           // -50..+50
    var highWarmth: Double = 0.0        // -50..+50
    var highTint: Double = 0.0          // -50..+50
    var saturation: Double = 8.0        // -100..+100
    var analysis: Analysis?
    /// Film Lab 2 (Film.swift). nil: this photo uses the older conversion above
    var print: String?

    /// Copies creative look controls from another recipe while keeping this photo's own density analysis.
    mutating func applyLook(from other: Recipe) {
      let own = analysis, mine = print.flatMap(FilmPrint.init(text:))
      self = other
      self.analysis = own
      if let look = other.print.flatMap(FilmPrint.init(text:)) { self.print = mine.map { var p = $0; p.copyLook(from: look); return p.text } }
    }
  }

  // MARK: - sRGB Transfer Helpers (matching render.c)
  @inline(__always) static func srgbToLinear(_ x: Double) -> Double {
    let v = min(1.0, max(0.0, x))
    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
  }

  @inline(__always) static func linearToSRGB(_ x: Double) -> Double {
    let v = min(1.0, max(0.0, x))
    return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
  }

  // MARK: - Step 1: Sensitometric Negative Analysis
  /// Analyzes the cropped negative (with border buffer inset) right before the RGB tone curves in render.c.
  static func analyze(pic: Pic, profile: Profile, neutral: [Double], settings: Obj, borderBuffer: Double = 6.0) -> Analysis {
    let b = box(settings)
    let inset = min(0.30, max(0.0, borderBuffer / 100.0))
    let cwFrac = b[2] - b[0], chFrac = b[3] - b[1]
    let x0f = b[0] + cwFrac * inset, x1f = b[2] - cwFrac * inset
    let y0f = b[1] + chFrac * inset, y1f = b[3] - chFrac * inset
    let x0 = min(pic.w - 1, max(0, Int(x0f * Double(pic.w))))
    let y0 = min(pic.h - 1, max(0, Int(y0f * Double(pic.h))))
    let cw = max(1, min(pic.w - x0, Int((x1f - x0f) * Double(pic.w))))
    let ch = max(1, min(pic.h - y0, Int((y1f - y0f) * Double(pic.h))))
    let scale = min(1.0, 320.0 / Double(max(cw, ch)))
    let W = max(1, Int((Double(cw) * scale).rounded()))
    let H = max(1, Int((Double(ch) * scale).rounded()))

    // Run exact pre-curve render stage (white balance + exposure + camera profile -> sRGB-encoded ProPhoto)
    var baseSettings = Obj()
    for k in ["WhiteBalance", "Temperature", "Tint", "Exposure2012"] { baseSettings[k] = settings[k] }
    baseSettings["ToneCurvePV2012"] = .arr([0, 0, 255, 255])
    baseSettings["ToneCurvePV2012Red"] = .arr([0, 0, 255, 255])
    baseSettings["ToneCurvePV2012Green"] = .arr([0, 0, 255, 255])
    baseSettings["ToneCurvePV2012Blue"] = .arr([0, 0, 255, 255])
    let basePlan = Plan(profile, neutral, baseSettings, nil)

    let count = W * H
    let buf = UnsafeMutablePointer<Float>.allocate(capacity: count * 3)
    defer { buf.deallocate() }
    nr_cut(pic.p, Int32(pic.w), Int32(pic.h), Int32(x0), Int32(y0), Int32(cw), Int32(ch), Int32(W), Int32(H), buf)
    basePlan.with { nr_render($0, buf, buf, count) }

    // 2048-bin histogram per channel in sRGB-encoded ProPhoto space [0, 1]
    let bins = 2048
    var hist = [[Int]](repeating: [Int](repeating: 0, count: bins), count: 3)
    var valid = 0
    for i in 0..<count {
      let r = Double(buf[3 * i]), g = Double(buf[3 * i + 1]), bl = Double(buf[3 * i + 2])
      // Skip pure hard-clipped light-table / opaque black film-holder border pixels when possible
      if (r >= 0.995 && g >= 0.995 && bl >= 0.995) || (r <= 0.035 && g <= 0.035 && bl <= 0.035) { continue }
      hist[0][min(bins - 1, max(0, Int(r * Double(bins - 1) + 0.5)))] += 1
      hist[1][min(bins - 1, max(0, Int(g * Double(bins - 1) + 0.5)))] += 1
      hist[2][min(bins - 1, max(0, Int(bl * Double(bins - 1) + 0.5)))] += 1
      valid += 1
    }
    // Fallback if image is almost entirely clipped
    if valid < max(16, count / 10) {
      hist = [[Int]](repeating: [Int](repeating: 0, count: bins), count: 3)
      valid = count
      for i in 0..<count {
        for c in 0..<3 {
          let v = Double(buf[3 * i + c])
          hist[c][min(bins - 1, max(0, Int(v * Double(bins - 1) + 0.5)))] += 1
        }
      }
    }

    let qs = Analysis.quantiles
    var densities = [[Double]](repeating: [Double](repeating: 0, count: qs.count), count: 3)
    for c in 0..<3 {
      var cum = 0
      var qi = 0
      for bIdx in 0..<bins {
        cum += hist[c][bIdx]
        while qi < qs.count && Double(cum) >= qs[qi] * Double(valid) {
          let x = (Double(bIdx) + 0.5) / Double(bins)
          let lin = max(1e-5, srgbToLinear(x))
          densities[c][qi] = -log10(lin)
          qi += 1
        }
      }
      while qi < qs.count {
        let lin = max(1e-5, srgbToLinear(1.0))
        densities[c][qi] = -log10(lin)
        qi += 1
      }
    }
    return Analysis(density: densities)
  }

  // MARK: - Step 2: Optical Density Inversion + RA-4 Print Curve Synthesis
  /// Evaluates a smooth S-curve contrast shaping around pivot 0.5 with endpoints pinned at 0 and 1.
  private static func sCurve(_ y: Double, strength: Double) -> Double {
    let v = min(1.0, max(0.0, y))
    if abs(strength) < 1e-6 { return v }
    // Smooth sine-based S-curve: preserves 0, 0.5, 1 and stays monotonic for |strength| <= 0.28
    let k = min(0.26, max(-0.26, strength))
    return min(1.0, max(0.0, v - k * sin(2.0 * .pi * v) / (2.0 * .pi)))
  }

  /// Generates Lightroom-compatible Develop settings (RGB spline curves + saturation/B&W) from a Recipe.
  static func developSettings(for recipe: Recipe) -> Obj {
    guard let analysis = recipe.analysis, analysis.density.count == 3 else { return Obj() }

    // 1. Clip quantiles from whiteClip / blackClip (-50..+50)
    // Default clip ~0.35% on highlights (low-q) and 0.45% on shadows (high-q) for clean dynamic range.
    let wq = min(0.05, max(0.0005, 0.0035 * pow(2.0, recipe.whiteClip / 16.0)))
    let bq = min(0.9995, max(0.95, 1.0 - 0.0045 * pow(2.0, recipe.blackClip / 16.0)))

    var dBlack = [0.0, 0.0, 0.0]
    var dWhite = [0.0, 0.0, 0.0]
    var dMid = [0.0, 0.0, 0.0]
    for c in 0..<3 {
      let lowD = analysis.density(channel: c, q: bq)   // high transmittance = film base / shadows
      let highD = analysis.density(channel: c, q: wq)  // low transmittance = dense negative / highlights
      let span = max(0.10, highD - lowD)
      // Negative clip values expand headroom smoothly beyond measured endpoints
      let blackPad = recipe.blackClip < 0 ? (-recipe.blackClip / 50.0) * 0.14 * span : 0.0
      let whitePad = recipe.whiteClip < 0 ? (-recipe.whiteClip / 50.0) * 0.14 * span : 0.0
      dBlack[c] = lowD - blackPad
      dWhite[c] = highD + whitePad
      dMid[c] = analysis.density(channel: c, q: 0.50)
    }

    // For B&W film, lock all three channels to the neutral luminance (green-weighted) density so no colour cast occurs
    if recipe.filmType == .bw {
      let bAvg = 0.25 * dBlack[0] + 0.60 * dBlack[1] + 0.15 * dBlack[2]
      let wAvg = 0.25 * dWhite[0] + 0.60 * dWhite[1] + 0.15 * dWhite[2]
      let mAvg = 0.25 * dMid[0] + 0.60 * dMid[1] + 0.15 * dMid[2]
      dBlack = [bAvg, bAvg, bAvg]
      dWhite = [wAvg, wAvg, wAvg]
      dMid = [mAvg, mAvg, mAvg]
    }

    // 2. Auto Midtone Layer-Gamma Matching (corrects unequal C-41 dye gammas & scanner backlight tint)
    var mNorm = [0.5, 0.5, 0.5]
    for c in 0..<3 {
      mNorm[c] = min(0.86, max(0.14, (dMid[c] - dBlack[c]) / max(0.10, dWhite[c] - dBlack[c])))
    }
    let mAvg = (mNorm[0] + mNorm[1] + mNorm[2]) / 3.0
    // Gentle auto-exposure pull toward natural middle density (~0.47) for well-exposed starting frames
    let targetBaseMid = mAvg * 0.65 + 0.47 * 0.35
    let autoFrac = min(1.0, max(0.0, recipe.autoColor / 100.0))

    var layerGamma = [1.0, 1.0, 1.0]
    for c in 0..<3 {
      let target = mNorm[c] + autoFrac * (targetBaseMid - mNorm[c])
      let g = log(min(0.88, max(0.12, target))) / log(mNorm[c])
      layerGamma[c] = min(1.65, max(0.60, g))
    }

    // 3. Tone Profile characteristics (RA-4 paper response + subtle lab colour signatures)
    let profilePaperK: Double     // Print log-latitude (higher = richer/deeper mid-shadows, lower = flatter)
    let profileSCurve: Double     // Print S-curve toe/shoulder strength
    let profileToeLift: Double    // Soft shadow floor lift
    let profileShoulder: Double   // Highlight roll-off compression
    let profileRGBShift: [Double] // Subtle per-channel lab character [R, G, B]
    switch recipe.toneProfile {
    case .standard:
      profilePaperK = 1.32; profileSCurve = 0.10; profileToeLift = 0.008; profileShoulder = 0.06; profileRGBShift = [0, 0, 0]
    case .cinematic:
      profilePaperK = 1.18; profileSCurve = 0.04; profileToeLift = 0.025; profileShoulder = 0.14; profileRGBShift = [0.008, 0.003, -0.006]
    case .punchy:
      profilePaperK = 1.48; profileSCurve = 0.20; profileToeLift = 0.000; profileShoulder = 0.04; profileRGBShift = [0.004, 0.0, -0.004]
    case .warm:
      profilePaperK = 1.34; profileSCurve = 0.11; profileToeLift = 0.012; profileShoulder = 0.09; profileRGBShift = [0.022, 0.004, -0.026]
    case .cool:
      profilePaperK = 1.30; profileSCurve = 0.11; profileToeLift = 0.010; profileShoulder = 0.08; profileRGBShift = [-0.018, 0.006, 0.020]
    case .linear:
      profilePaperK = 1.05; profileSCurve = 0.00; profileToeLift = 0.000; profileShoulder = 0.00; profileRGBShift = [0, 0, 0]
    }

    // Global dichroic color head filters (in normalized exposure units)
    let wShift = recipe.warmth / 100.0 * 0.16
    let tShift = recipe.tint / 100.0 * 0.14
    let colorShift: [Double] = [
      wShift + 0.45 * tShift + (recipe.filmType == .color ? profileRGBShift[0] : 0),
      -0.90 * tShift + (recipe.filmType == .color ? profileRGBShift[1] : 0),
      -wShift + 0.45 * tShift + (recipe.filmType == .color ? profileRGBShift[2] : 0)
    ]

    // Zonal dichroic splits (Shadows, Midtones, Highlights)
    func zonalShift(_ c: Int, _ y: Double) -> Double {
      if recipe.filmType == .bw { return 0 }
      let sW = (1 - y) * (1 - y)
      let mW = 4 * y * (1 - y)
      let hW = y * y
      let sw = recipe.shadowWarmth / 50.0 * 0.09, st = recipe.shadowTint / 50.0 * 0.08
      let mw = recipe.midWarmth / 50.0 * 0.09,    mt = recipe.midTint / 50.0 * 0.08
      let hw = recipe.highWarmth / 50.0 * 0.09,   ht = recipe.highTint / 50.0 * 0.08
      let w = sW * sw + mW * mw + hW * hw
      let t = sW * st + mW * mt + hW * ht
      switch c {
      case 0: return w + 0.45 * t
      case 1: return -0.90 * t
      default: return -w + 0.45 * t
      }
    }

    // Tone parameters
    let brightShift = recipe.brightness / 100.0 * 0.28
    let contrastK = profileSCurve + (recipe.contrast / 100.0) * 0.22
    let hiAmt = recipe.highlights / 100.0 * 0.24
    let shAmt = recipe.shadows / 100.0 * 0.24
    let whAmt = recipe.whites / 100.0 * 0.16
    let blAmt = recipe.blacks / 100.0 * 0.16
    let paperK = max(0.65, min(2.1, profilePaperK + (recipe.contrast / 100.0) * 0.22))
    let denom = pow(10.0, paperK) - 1.0

    // Evaluate continuous transfer curve for each channel across 256 levels, then fit an exact compact cubic spline
    var result: Obj = [
      "ToneCurvePV2012": .arr([0, 0, 255, 255]),
      "MaskGroupBasedCorrections": .arr([]),
      "ConvertToGrayscale": .bool(recipe.filmType == .bw),
      "Saturation": .num(recipe.filmType == .bw ? 0 : recipe.saturation),
      "Exposure2012": .num(0)
    ]

    let keys = ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"]
    for c in 0..<3 {
      let dB = dBlack[c]
      let dSpan = max(0.10, dWhite[c] - dBlack[c])
      let gLayer = layerGamma[c]
      let cShift = colorShift[c]

      var target = [Double](repeating: 0, count: 256)
      for xi in 0..<256 {
        let x = Double(xi) / 255.0
        let lin = max(1e-5, srgbToLinear(x))
        let D = -log10(lin)
        // Normalized optical density u: 0 = film base (black), 1 = densest negative (white)
        var u = (D - dB) / dSpan
        // Soft hyperbolic roll-off outside [0, 1] so dense highlights & deep shadows don't form harsh digital kinks
        if u > 1.0 {
          let ex = u - 1.0
          u = 1.0 + 0.08 * ex / (ex + 0.08)
        } else if u < 0.0 {
          let ex = -u
          u = -0.06 * ex / (ex + 0.06)
        }
        // Apply midtone layer-gamma matching in [0, 1]
        let uClamped = min(1.0, max(0.0, u))
        var uAdj = pow(uClamped, gLayer)
        // Exposure (brightness) & optical enlarger color head filter in log-density space
        uAdj = min(1.15, max(-0.10, uAdj + brightShift + cShift))
        // Convert log-exposure uAdj -> linear scene reflectance -> sRGB perceptual lightness
        let uPos = max(0.0, uAdj)
        let linScene = (pow(10.0, paperK * min(1.15, uPos)) - 1.0) / denom
        var y = linearToSRGB(min(1.0, max(0.0, linScene)))
        // Paper shoulder compression (protects highlights organically)
        if profileShoulder > 0 && y > 0.65 {
          let t = (y - 0.65) / 0.35
          y -= profileShoulder * t * t * (1.0 - 0.35 * t) * 0.25
        }
        // Paper contrast S-curve
        y = sCurve(y, strength: contrastK)
        // Smooth Highlights / Shadows / Whites / Blacks tone zones
        let hiMask = y * y * (3.0 - 2.0 * y)           // strong in upper tones, 0 at black
        let shMask = (1.0 - y) * (1.0 - y) * (1.0 + 2.0 * y) // strong in lower tones, 0 at white
        y += hiAmt * hiMask * (1.0 - y * 0.35)
        y += shAmt * shMask * (0.25 + y * 0.75)
        y += whAmt * y * y
        y += blAmt * (1.0 - y) * (1.0 - y)
        // Zonal dichroic colour balance (Shadows / Midtones / Highlights)
        y += zonalShift(c, min(1.0, max(0.0, y)))
        // Gentle analog paper toe lift
        if profileToeLift > 0 {
          y = profileToeLift + y * (1.0 - profileToeLift)
        }
        target[xi] = min(255.0, max(0.0, y * 255.0))
      }

      // Enforce monotonic non-increasing negative->positive curve to eliminate any spline wobble
      for xi in 1..<256 {
        if target[xi] > target[xi - 1] { target[xi] = target[xi - 1] }
      }

      let pts = fitSpline(target: target, maxPoints: 28, tolerance: 0.35)
      result[keys[c]] = .arr(pts.map { .num($0) })
    }

    return result
  }

  /// Fits a compact Lightroom cubic spline [x0, y0, x1, y1, ...] matching `target[0..255]` within `tolerance` levels
  /// using the exact `nr_spline` C evaluator so GPU/CPU/DNG output matches the physics curve with zero ringing.
  static func fitSpline(target: [Double], maxPoints: Int = 28, tolerance: Double = 0.35) -> [Double] {
    guard target.count == 256 else { return [0, 255, 255, 0] }
    // Find active transition region where curve leaves 255 and reaches 0
    var firstDrop = 0
    while firstDrop < 254 && target[firstDrop] >= target[0] - 0.5 { firstDrop += 1 }
    var lastDrop = 255
    while lastDrop > 1 && target[lastDrop] <= target[255] + 0.5 { lastDrop -= 1 }

    var xs = Set<Int>([0, 255])
    if firstDrop > 2 && firstDrop < 253 { xs.insert(max(1, firstDrop - 1)) }
    if lastDrop > 2 && lastDrop < 253 { xs.insert(min(254, lastDrop + 1)) }
    let mid = (firstDrop + lastDrop) / 2
    if mid > 1 && mid < 254 { xs.insert(mid) }

    var sorted = xs.sorted()
    var lut = [Float](repeating: 0, count: Table.N + 2)

    while sorted.count < maxPoints {
      let pts = sorted.flatMap { [Double($0), (target[$0] * 10.0).rounded() / 10.0] }
      pts.withUnsafeBufferPointer { nr_spline($0.baseAddress, Int32($0.count), &lut) }

      var worstErr = 0.0
      var worstX = -1
      for x in 1..<255 where !xs.contains(x) {
        let idx = Int((Double(x) / 255.0 * Double(Table.N)).rounded())
        let pred = Double(lut[min(Table.N, max(0, idx))]) * 255.0
        let err = abs(pred - target[x])
        if err > worstErr {
          worstErr = err
          worstX = x
        }
      }
      if worstErr <= tolerance || worstX < 0 { break }
      xs.insert(worstX)
      sorted = xs.sorted()
    }

    return sorted.flatMap { [Double($0), (target[$0] * 10.0).rounded() / 10.0] }
  }
}
