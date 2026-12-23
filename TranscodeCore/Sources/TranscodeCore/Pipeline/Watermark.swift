import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO

/// Renders a text or logo watermark once, positioned in output-frame coordinates (Core Image, bottom-left origin).
enum Watermark {
    static func image(_ w: WatermarkSettings, frameWidth: Int, frameHeight: Int) -> CIImage? {
        guard w.isActive, frameWidth > 0, frameHeight > 0 else { return nil }
        let base: CGImage?
        switch w.kind {
        case .none: base = nil
        case .text: base = text(w.text, fontSize: max(10, Double(frameHeight) * w.size * 0.3))
        case .image: base = w.imageData.flatMap { logo($0, width: max(16, Double(frameWidth) * w.size)) }
        }
        guard let cg = base else { return nil }
        let margin = Double(min(frameWidth, frameHeight)) * 0.035
        let iw = Double(cg.width), ih = Double(cg.height)
        let fw = Double(frameWidth), fh = Double(frameHeight)
        let origin: CGPoint = switch w.position {
        case .topLeft: CGPoint(x: margin, y: fh - ih - margin)
        case .topRight: CGPoint(x: fw - iw - margin, y: fh - ih - margin)
        case .bottomLeft: CGPoint(x: margin, y: margin)
        case .bottomRight: CGPoint(x: fw - iw - margin, y: margin)
        case .center: CGPoint(x: (fw - iw) / 2, y: (fh - ih) / 2)
        }
        let o = CGFloat(max(0, min(1, w.opacity)))
        // Premultiplied alpha: scale every channel to fade the mark.
        return CIImage(cgImage: cg)
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: o, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: o, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: o, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: o),
            ])
            .transformed(by: CGAffineTransform(translationX: origin.x.rounded(), y: origin.y.rounded()))
    }

    /// White text with a soft shadow so it reads on any background.
    static func text(_ string: String, fontSize: Double) -> CGImage? {
        let font = CTFontCreateWithName("SF Pro Display Semibold" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let pad = fontSize * 0.4
        let w = Int((bounds.width + pad * 2).rounded(.up)), h = Int((bounds.height + pad * 2).rounded(.up))
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setShadow(offset: CGSize(width: 0, height: -fontSize * 0.04), blur: fontSize * 0.18, color: CGColor(gray: 0, alpha: 0.55))
        ctx.textPosition = CGPoint(x: pad - bounds.minX, y: pad - bounds.minY)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    static func logo(_ data: Data, width: Double) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let scale = width / Double(img.width)
        let w = max(1, Int((Double(img.width) * scale).rounded())), h = max(1, Int((Double(img.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
