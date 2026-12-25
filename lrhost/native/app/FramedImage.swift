import CoreImage
import UIKit

extension Framing {
  /// Core Image uses bottom-left coordinates and a forward transform. The
  /// Metal preview samples in the other direction, with y pointing down.
  func apply(to input: CIImage) -> CIImage {
    guard self != Framing() else { return input }
    let size = input.extent, ratio = size.width / size.height
    let map = mapping(aspect: ratio)
    var sample = CGAffineTransform(a: map.a, b: -map.c / ratio, c: -map.b * ratio, d: map.d, tx: 0, ty: 0)
    let center = CGPoint(x: size.midX, y: size.midY)
    let delta = center.applying(sample)
    sample.tx = center.x - delta.x
    sample.ty = center.y - delta.y
    return input.clampedToExtent().transformed(by: sample.inverted()).cropped(to: size)
  }

  // Interpolate in the selected colour space. Keep 16-bit TIFF/PNG precision.
  private static let context = CIContext(options: [.workingColorSpace: NSNull(),
    .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
  func apply(to b: Engine.Bitmap, space: Space) throws -> Engine.Bitmap {
    guard self != Framing() else { return b }
    guard b.channels == 4, let image = CGImage.rgbx(b.data, b.w, b.h, b.bits, space.cg) else {
      throw Fail("Could not frame this photo")
    }
    let output = apply(to: CIImage(cgImage: image))
    var data = Data(count: b.data.count)
    data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
      Self.context.render(output, toBitmap: bytes.baseAddress!, rowBytes: b.w * b.bits / 2,
                          bounds: output.extent, format: b.bits == 16 ? .RGBA16 : .RGBA8, colorSpace: space.cg)
    }
    return Engine.Bitmap(w: b.w, h: b.h, bits: b.bits, channels: b.channels, data: data)
  }

  func thumbnail(_ image: UIImage) -> UIImage {
    guard self != Framing(), let raw = image.cgImage else { return image }
    let upright = CIImage(cgImage: raw).oriented(image.imageOrientation == .right ? .right : image.imageOrientation == .left ? .left : image.imageOrientation == .down ? .down : .up)
    let result = apply(to: upright)
    return Self.context.createCGImage(result, from: result.extent, format: .RGBA8, colorSpace: Space.sRGB.cg)
      .map { UIImage(cgImage: $0) } ?? image
  }
}

extension UIImage {
  func framed(_ framing: Framing) -> UIImage { framing.thumbnail(self) }
}
