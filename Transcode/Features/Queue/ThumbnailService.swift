import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import TranscodeCore
import UniformTypeIdentifiers

/// Lazily generated, disk-cached thumbnails (~/Library/Caches/…/Thumbnails).
actor ThumbnailService {
    static let shared = ThumbnailService()
    private let directory: URL
    private var memory: [String: CGImage] = [:]
    /// About 1 MB each; the rest are read back from disk.
    private let memoryLimit = 200

    private func remember(_ image: CGImage, _ key: String) {
        if memory.count >= memoryLimit { memory.removeAll() }
        memory[key] = image
    }

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        directory = caches.appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func key(for url: URL) -> String {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let digest = SHA256.hash(data: Data("\(url.path)|\(mtime)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    func thumbnail(for url: URL, kind: MediaKindHint, maxPixel: Int = 640) async -> CGImage? {
        let k = key(for: url)
        if let m = memory[k] { return m }
        let file = directory.appendingPathComponent("\(k).jpg")
        if let src = CGImageSourceCreateWithURL(file as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            remember(img, k)
            return img
        }
        let image: CGImage?
        switch kind {
        case .image:
            image = Self.imageThumbnail(url, maxPixel: maxPixel)
        case .video:
            image = await Self.videoThumbnail(url, maxPixel: maxPixel)
        case .audio:
            if let art = await Self.artwork(url, maxPixel: maxPixel) {
                image = art
            } else {
                image = await Task.detached(priority: .utility) { Self.waveform(url) }.value
            }
        }
        guard let image else { return nil }
        remember(image, k)
        if let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        return image
    }

    enum MediaKindHint: Sendable { case video, audio, image }

    static func imageThumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary)
    }

    static func videoThumbnail(_ url: URL, maxPixel: Int) async -> CGImage? {
        let asset = AVURLAsset(url: ForeignMedia.preparedURL(for: url) ?? url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let t = CMTime(seconds: min(max(0, duration * 0.1), 10), preferredTimescale: 600)
        return try? await gen.image(at: t).image
    }

    static func artwork(_ url: URL, maxPixel: Int) async -> CGImage? {
        let asset = AVURLAsset(url: ForeignMedia.preparedURL(for: url) ?? url)
        guard let items = try? await asset.load(.commonMetadata),
              let art = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first,
              let data = try? await art.load(.dataValue),
              let src = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary)
    }

    /// Loudness across the whole file as bars, for audio without cover art. Reads a short slice per bar, so long files stay quick.
    static func waveform(_ url: URL, bars: Int = 36) -> CGImage? {
        guard let file = try? AVAudioFile(forReading: ForeignMedia.preparedURL(for: url) ?? url), file.length > 0 else { return nil }
        let step = max(1, file.length / AVAudioFramePosition(bars))
        let slice = AVAudioFrameCount(min(step, 8192))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: slice) else { return nil }
        var levels: [Float] = []
        for bar in 0..<bars {
            file.framePosition = min(file.length - 1, AVAudioFramePosition(bar) * step)
            guard (try? file.read(into: buffer, frameCount: slice)) != nil, let samples = buffer.floatChannelData?[0] else {
                levels.append(0)
                continue
            }
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<n { sum += samples[i * buffer.stride] * samples[i * buffer.stride] }
            levels.append(n > 0 ? (sum / Float(n)).squareRoot() : 0)
        }
        guard let peak = levels.max(), peak > 0 else { return nil }

        let width = 640, height = 360
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 0.09, green: 0.14, blue: 0.21, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.49, green: 0.71, blue: 0.95, alpha: 1))
        let pitch = CGFloat(width) / CGFloat(bars)
        for (i, level) in levels.enumerated() {
            // The square root lifts quiet passages enough to see.
            let h = max(6, CGFloat((level / peak).squareRoot()) * CGFloat(height) * 0.62)
            let bar = CGRect(x: CGFloat(i) * pitch + pitch * 0.2, y: (CGFloat(height) - h) / 2, width: pitch * 0.6, height: h)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: pitch * 0.3, cornerHeight: pitch * 0.3, transform: nil))
        }
        context.fillPath()
        return context.makeImage()
    }

    /// A frame at a specific time, for previews and compare.
    static func frame(_ url: URL, at seconds: Double, maxPixel: Int) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: ForeignMedia.preparedURL(for: url) ?? url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        return try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    func clear() {
        memory.removeAll()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
