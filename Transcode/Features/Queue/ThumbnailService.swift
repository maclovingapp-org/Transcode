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
            memory[k] = img
            return img
        }
        let image: CGImage?
        switch kind {
        case .image:
            image = Self.imageThumbnail(url, maxPixel: maxPixel)
        case .video:
            image = await Self.videoThumbnail(url, maxPixel: maxPixel)
        case .audio:
            image = await Self.artwork(url, maxPixel: maxPixel)
        }
        guard let image else { return nil }
        memory[k] = image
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
