import AVFoundation
import CoreGraphics
import Foundation

/// Detects letterbox / pillarbox black bars by sampling a few frames.
public enum CropDetector {
    public static func detect(url: URL, info: MediaInfo, samples: Int = 6) async -> CropSettings? {
        guard let v = info.primaryVideo, info.duration > 0 else { return nil }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let probeWidth = 480
        gen.maximumSize = CGSize(width: probeWidth, height: probeWidth)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)

        var top = Int.max, bottom = Int.max, left = Int.max, right = Int.max
        var scale = 1.0
        var found = 0
        for i in 0..<samples {
            let t = info.duration * (Double(i) + 0.5) / Double(samples)
            guard let img = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image,
                  let bars = bars(in: img) else { continue }
            scale = Double(v.displayWidth) / Double(img.width)
            top = min(top, bars.top); bottom = min(bottom, bars.bottom)
            left = min(left, bars.left); right = min(right, bars.right)
            found += 1
        }
        guard found > 0 else { return nil }
        func px(_ n: Int) -> Int { max(0, Int((Double(n) * scale / 2).rounded(.down)) * 2) }
        let c = CropSettings(mode: .manual, top: px(top), bottom: px(bottom), left: px(left), right: px(right))
        return (c.top + c.bottom + c.left + c.right) > 0 ? c : CropSettings(mode: .none)
    }

    /// Rows/columns from each edge whose mean luma stays under ~7 %.
    static func bars(in image: CGImage) -> (top: Int, bottom: Int, left: Int, right: Int)? {
        let w = image.width, h = image.height
        guard w > 8, h > 8, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = data.bindMemory(to: UInt8.self, capacity: w * h)
        let threshold = 18.0
        func rowDark(_ y: Int) -> Bool {
            var sum = 0
            for x in 0..<w { sum += Int(p[y * w + x]) }
            return Double(sum) / Double(w) < threshold
        }
        func colDark(_ x: Int) -> Bool {
            var sum = 0
            for y in 0..<h { sum += Int(p[y * w + x]) }
            return Double(sum) / Double(h) < threshold
        }
        var t = 0; while t < h / 3 && rowDark(t) { t += 1 }
        var b = 0; while b < h / 3 && rowDark(h - 1 - b) { b += 1 }
        var l = 0; while l < w / 3 && colDark(l) { l += 1 }
        var r = 0; while r < w / 3 && colDark(w - 1 - r) { r += 1 }
        // A fully black frame tells us nothing.
        if t >= h / 3 && b >= h / 3 { return (0, 0, 0, 0) }
        return (t, b, l, r)
    }
}
