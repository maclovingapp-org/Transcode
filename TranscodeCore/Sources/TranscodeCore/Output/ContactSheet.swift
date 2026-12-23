import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO

public struct ContactSheetSettings: Codable, Sendable, Hashable {
    public var columns = 4
    public var rows = 4
    /// Sheet width in pixels; the height follows from the video's aspect ratio.
    public var width = 1600
    public var showTimestamps = true
    public var showHeader = true
    /// `.jpeg`, `.png` or `.heic`.
    public var format: ContainerFormat = .jpeg
    /// Lossy quality for JPEG / HEIC (0–1).
    public var quality = 0.85

    public init(columns: Int = 4, rows: Int = 4, width: Int = 1600, showTimestamps: Bool = true, showHeader: Bool = true,
                format: ContainerFormat = .jpeg, quality: Double = 0.85) {
        self.columns = columns
        self.rows = rows
        self.width = width
        self.showTimestamps = showTimestamps
        self.showHeader = showHeader
        self.format = format
        self.quality = quality
    }
}

/// A grid of evenly spaced frames with timestamps and a header (file name, duration, size, codecs).
public enum ContactSheet {
    public static let formats: [ContainerFormat] = [.jpeg, .png, .heic]

    /// Renders the sheet to `url` and returns the file's size in bytes.
    public static func make(source: URL, info: MediaInfo, settings: ContactSheetSettings, to url: URL,
                            control: JobControl? = nil) async throws -> Int64 {
        guard formats.contains(settings.format) else {
            throw TranscodeError.invalidSettings("a contact sheet can't be saved as \(settings.format.displayName)")
        }
        let columns = min(max(1, settings.columns), 20)
        let rows = min(max(1, settings.rows), 40)
        let width = min(max(320, settings.width), 16384)

        let asset = AVURLAsset(url: try await ForeignMedia.readableURL(for: source))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw TranscodeError.invalidSettings("a contact sheet needs a video")
        }
        var aspect = 16.0 / 9
        if let v = info.primaryVideo, v.displayWidth > 0, v.displayHeight > 0 {
            aspect = Double(v.displayWidth) / Double(v.displayHeight)
        } else {
            let size = try await track.load(.naturalSize).applying(try await track.load(.preferredTransform))
            if size.width != 0, size.height != 0 { aspect = abs(size.width / size.height) }
        }
        var duration = info.duration
        if duration <= 0 { duration = try await asset.load(.duration).seconds }

        // Layout, in pixels.
        let W = Double(width)
        let margin = max(8, (W * 0.02).rounded())
        let gap = max(4, (W * 0.008).rounded())
        let tileW = ((W - 2 * margin - Double(columns - 1) * gap) / Double(columns)).rounded(.down)
        let tileH = (tileW / aspect).rounded()
        let titleSize = max(13, W * 0.016)
        let infoSize = max(10, W * 0.0105)
        let headerH = settings.showHeader ? (titleSize * 1.3 + infoSize * 1.6 + margin * 0.5).rounded() : 0
        let H = margin * 2 + headerH + Double(rows) * tileH + Double(rows - 1) * gap

        guard let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw TranscodeError.imageFailed("the sheet is too large")
        }
        ctx.setFillColor(CGColor(srgbRed: 0.965, green: 0.965, blue: 0.972, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .high

        if settings.showHeader {
            let title = CTFontCreateUIFontForLanguage(.emphasizedSystem, titleSize, nil)!
            let body = CTFontCreateUIFontForLanguage(.system, infoSize, nil)!
            let top = H - margin
            draw(source.lastPathComponent, font: title, color: CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1),
                 at: CGPoint(x: margin, y: top - titleSize), maxWidth: W - 2 * margin, in: ctx)
            draw(headerLine(info, duration: duration), font: body, color: CGColor(srgbRed: 0.43, green: 0.43, blue: 0.45, alpha: 1),
                 at: CGPoint(x: margin, y: top - titleSize * 1.3 - infoSize * 1.25), maxWidth: W - 2 * margin, in: ctx)
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: tileW, height: tileH)
        let count = columns * rows
        let span = duration * 0.94
        let step = count > 1 ? span / Double(count - 1) : 0
        let tolerance = CMTime(seconds: min(2, max(0.04, step / 4)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let radius = max(2, tileW * 0.015)
        let label = CTFontCreateUIFontForLanguage(.system, max(9, min(tileH * 0.09, tileW * 0.05)), nil)!
        var drawn = 0
        for i in 0..<count {
            try control?.checkpoint()
            try Task.checkCancellation()
            let t = count > 1 ? duration * 0.03 + step * Double(i) : duration / 2
            let col = i % columns, row = i / columns
            let rect = CGRect(x: margin + Double(col) * (tileW + gap), y: H - margin - headerH - Double(row + 1) * tileH - Double(row) * gap,
                              width: tileW, height: tileH)
            let frame = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600))
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
            ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1))
            ctx.fill(rect)
            if let image = frame?.image {
                // Aspect-fit (frames can differ from the nominal aspect by a pixel or two).
                let s = min(rect.width / Double(image.width), rect.height / Double(image.height))
                let w = Double(image.width) * s, h = Double(image.height) * s
                ctx.draw(image, in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
                drawn += 1
            }
            ctx.restoreGState()
            if settings.showTimestamps {
                let seconds = frame.map { $0.actualTime.seconds } ?? t
                stamp(clock(seconds.isFinite ? seconds : t), font: label, in: rect, ctx: ctx)
            }
        }
        guard drawn > 0 else { throw TranscodeError.imageFailed("no frames could be read from the video") }

        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, settings.format.utType.identifier as CFString, 1, nil) else {
            throw TranscodeError.imageFailed("couldn't create the image file")
        }
        var props: [CFString: Any] = [:]
        if settings.format != .png { props[kCGImageDestinationLossyCompressionQuality] = min(1, max(0, settings.quality)) }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TranscodeError.imageFailed("couldn't write the contact sheet") }
        return fileSize(url)
    }

    /// "1:23:45" or "12:34".
    public static func clock(_ seconds: Double) -> String {
        let t = max(0, Int(seconds.rounded(.down)))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func headerLine(_ info: MediaInfo, duration: Double) -> String {
        var parts = ["Duration \(clock(duration.rounded()))"]
        if let v = info.primaryVideo {
            parts.append("\(v.displayWidth) × \(v.displayHeight)")
            var codecs = v.codec?.displayName ?? v.codecFourCC
            if let a = info.audio.first { codecs += ", \(a.codecName)" }
            parts.append(codecs)
            if v.nominalFrameRate > 0 {
                let fps = v.nominalFrameRate
                parts.append(abs(fps - fps.rounded()) < 0.01 ? "\(Int(fps.rounded())) fps" : String(format: "%.3g fps", fps))
            }
        }
        if info.fileSize > 0 { parts.append(ByteCountFormatter.string(fromByteCount: info.fileSize, countStyle: .file)) }
        return parts.joined(separator: "  ·  ")
    }

    private static func line(_ s: String, font: CTFont, color: CGColor) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
    }

    private static func draw(_ s: String, font: CTFont, color: CGColor, at point: CGPoint, maxWidth: Double, in ctx: CGContext) {
        var l = line(s, font: font, color: color)
        if CTLineGetTypographicBounds(l, nil, nil, nil) > maxWidth,
           let truncated = CTLineCreateTruncatedLine(l, maxWidth, .middle, line("…", font: font, color: color)) {
            l = truncated
        }
        ctx.textPosition = point
        CTLineDraw(l, ctx)
    }

    /// A timestamp in a translucent pill at the tile's bottom-right corner.
    private static func stamp(_ s: String, font: CTFont, in rect: CGRect, ctx: CGContext) {
        let l = line(s, font: font, color: CGColor(gray: 1, alpha: 1))
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let w = CTLineGetTypographicBounds(l, &ascent, &descent, nil)
        let size = CTFontGetSize(font)
        let padX = size * 0.45, padY = size * 0.22
        let pill = CGRect(x: rect.maxX - w - padX * 2 - size * 0.35, y: rect.minY + size * 0.35,
                          width: w + padX * 2, height: ascent + descent + padY * 2)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.6))
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: pill.height / 2.5, cornerHeight: pill.height / 2.5, transform: nil))
        ctx.fillPath()
        ctx.textPosition = CGPoint(x: pill.minX + padX, y: pill.minY + padY + descent)
        CTLineDraw(l, ctx)
    }
}
