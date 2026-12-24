import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImagePipeline {
    /// Converts one still image (all frames for animated sources when the output supports it).
    static func convert(source: URL, to output: URL, settings: EncodeSettings, quality: Double? = nil) throws -> Int64 {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw TranscodeError.imageFailed("macOS couldn't read the image")
        }
        let format = settings.image.format
        let count = CGImageSourceGetCount(src)
        let animatedOut = [.gif, .png, .heics].contains(format) && count > 1
        let frames = animatedOut ? count : 1
        guard let dest = CGImageDestinationCreateWithURL(output as CFURL, format.utType.identifier as CFString, frames, nil) else {
            throw TranscodeError.imageFailed("\(format.displayName) isn't writable on this Mac")
        }
        let q = quality ?? settings.image.quality
        for i in 0..<frames {
            guard let image = try orientedImage(src, index: i, settings: settings) else {
                throw TranscodeError.imageFailed("frame \(i) couldn't be decoded")
            }
            var props: [CFString: Any] = [:]
            if !settings.image.stripMetadata, let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] {
                props = p
                props[kCGImagePropertyOrientation] = 1 // pixels are already upright
                props.removeValue(forKey: kCGImagePropertyPixelWidth)
                props.removeValue(forKey: kCGImagePropertyPixelHeight)
                if settings.image.stripMetadata == false, var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                    tiff[kCGImagePropertyTIFFOrientation] = 1
                    props[kCGImagePropertyTIFFDictionary] = tiff
                }
            } else if animatedOut, let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] {
                // Keep frame timing even when stripping metadata.
                for key in [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyHEICSDictionary] {
                    if let v = p[key] { props[key] = v }
                }
            }
            props[kCGImageDestinationLossyCompressionQuality] = q
            if format == .heic || format == .jpeg || format == .avif { props[kCGImageDestinationEmbedThumbnail] = false }
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
        }
        if !settings.image.stripMetadata, frames == 1, format == .heic || format == .jpeg || format == .tiff {
            // Carry depth / disparity when present.
            for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
                if let aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, type), settings.image.maxPixelSize == nil,
                   settings.picture.isIdentity {
                    CGImageDestinationAddAuxiliaryDataInfo(dest, type, aux)
                }
            }
        }
        guard CGImageDestinationFinalize(dest) else { throw TranscodeError.imageFailed("the encoder refused this image") }
        return fileSize(output)
    }

    /// Decodes (optionally downsampled, via ImageIO's hardware-backed thumbnailer) and applies orientation + edits.
    static func orientedImage(_ src: CGImageSource, index: Int, settings: EncodeSettings) throws -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any] ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let maxSide = settings.image.maxPixelSize.map { min($0, max(w, h)) } ?? max(w, h)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxSide),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(src, index, opts as CFDictionary) else { return nil }
        let pic = settings.picture
        if !pic.isIdentity {
            var ci = CIImage(cgImage: image)
            ci = ci.oriented(ProcessingPlan.orientation(rotation: pic.rotation, mirrored: false))
            if pic.flipHorizontal { ci = ci.oriented(.upMirrored) }
            if pic.flipVertical { ci = ci.oriented(.downMirrored) }
            ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
            if pic.crop.mode == .manual {
                let sx = ci.extent.width / CGFloat(max(1, w)), c = pic.crop
                let r = CGRect(x: CGFloat(c.left) * sx, y: CGFloat(c.bottom) * sx,
                               width: ci.extent.width - CGFloat(c.left + c.right) * sx,
                               height: ci.extent.height - CGFloat(c.top + c.bottom) * sx).integral
                if r.width > 1, r.height > 1 { ci = ci.cropped(to: r) }
            }
            if settings.filters.grayscale { ci = ci.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]) }
            if let out = FrameProcessor.sharedContext.createCGImage(ci, from: ci.extent, format: .RGBA8,
                                                                   colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!) {
                image = out
            }
        } else if settings.filters.grayscale {
            let ci = CIImage(cgImage: image).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            if let out = FrameProcessor.sharedContext.createCGImage(ci, from: ci.extent) { image = out }
        }
        return image
    }

    /// Binary-searches lossy quality to land under a byte budget (≤ 6 iterations).
    static func convertToTarget(source: URL, to output: URL, settings: EncodeSettings, targetBytes: Int64) throws -> Int64 {
        var lo = 0.05, hi = 0.95
        var best: Data?
        let scratch = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).transcode-partial.\(settings.image.format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        for _ in 0..<6 {
            let mid = (lo + hi) / 2
            let size = try convert(source: source, to: scratch, settings: settings, quality: mid)
            if size <= targetBytes {
                best = try Data(contentsOf: scratch)
                lo = mid
            } else {
                hi = mid
            }
        }
        if best == nil {
            _ = try convert(source: source, to: scratch, settings: settings, quality: 0.02)
            best = try Data(contentsOf: scratch)
        }
        try best!.write(to: output)
        return fileSize(output)
    }

    /// Stitches images into one PDF, one page per image at its native size (72 dpi points).
    static func makePDF(from sources: [URL], to output: URL, settings: EncodeSettings, control: JobControl? = nil) throws -> Int64 {
        guard let consumer = CGDataConsumer(url: output as CFURL) else { throw TranscodeError.imageFailed("can't create PDF") }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, [kCGPDFContextCreator: "Transcode"] as CFDictionary)
        else { throw TranscodeError.imageFailed("can't create PDF") }
        for url in sources {
            try control?.checkpoint()
            try autoreleasepool {
                // A page that's missing without a word is worse than a failed job.
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = try orientedImage(src, index: 0, settings: settings) else {
                    throw TranscodeError.imageFailed("“\(url.lastPathComponent)” couldn't be read")
                }
                var box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let pageInfo = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary
                ctx.beginPDFPage(pageInfo)
                ctx.draw(image, in: box)
                ctx.endPDFPage()
            }
        }
        ctx.closePDF()
        return fileSize(output)
    }

    /// Extracts one frame from a video.
    static func extractFrame(asset: AVAsset, at seconds: Double, to output: URL, settings: EncodeSettings) async throws -> Int64 {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        if let m = settings.image.maxPixelSize { gen.maximumSize = CGSize(width: m, height: m) }
        let (image, _) = try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        try write(image, to: output, format: settings.image.format, quality: settings.image.quality)
        return fileSize(output)
    }

    static func write(_ image: CGImage, to url: URL, format: ContainerFormat, quality: Double) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.utType.identifier as CFString, 1, nil) else {
            throw TranscodeError.imageFailed("\(format.displayName) isn't writable on this Mac")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TranscodeError.imageFailed("write failed") }
    }
}

/// Decoded frames of an animation. ImageIO wants all of them before it writes anything, which is gigabytes for a few
/// minutes of video, so they wait in a temporary file that's mapped into memory instead of taking up memory.
final class FrameSpool {
    private struct Entry {
        var offset: Int, length: Int, width: Int, height: Int, bytesPerRow: Int
        var info: CGBitmapInfo
        var space: CGColorSpace
    }

    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).transcode-frames")
    private let handle: FileHandle
    private var entries: [Entry] = []
    private var size = 0

    init() throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw TranscodeError.outputNotWritable(folder: url.deletingLastPathComponent()) }
        handle = try FileHandle(forUpdating: url)
        // The open file stays usable, and nothing is left behind however the job ends.
        try FileManager.default.removeItem(at: url)
    }

    deinit { try? handle.close() }

    func append(_ image: CGImage) throws {
        try autoreleasepool {
            guard image.bitsPerPixel == 32, let space = image.colorSpace, let data = image.dataProvider?.data as Data? else {
                throw TranscodeError.imageFailed("a frame couldn't be read")
            }
            try handle.write(contentsOf: data)
            entries.append(Entry(offset: size, length: data.count, width: image.width, height: image.height, bytesPerRow: image.bytesPerRow,
                                 info: image.bitmapInfo, space: space))
            size += data.count
        }
    }

    /// The frames, backed by the file. The mapping lives as long as any of them.
    func images() throws -> [CGImage] {
        guard size > 0 else { return [] }
        guard let base = mmap(nil, size, PROT_READ, MAP_PRIVATE, handle.fileDescriptor, 0), base != MAP_FAILED else {
            throw TranscodeError.imageFailed("not enough memory for the frames")
        }
        let map = Mapping(base: base, size: size)
        return try entries.map { e in
            let bytes = Data(bytesNoCopy: base + e.offset, count: e.length, deallocator: .custom { _, _ in _ = map })
            let provider = CGDataProvider(data: bytes as CFData)
            guard let provider, let image = CGImage(width: e.width, height: e.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: e.bytesPerRow,
                                                    space: e.space, bitmapInfo: e.info, provider: provider, decode: nil, shouldInterpolate: false,
                                                    intent: .defaultIntent) else { throw TranscodeError.imageFailed("a frame couldn't be read") }
            return image
        }
    }

    private final class Mapping: Sendable {
        nonisolated(unsafe) let base: UnsafeMutableRawPointer
        let size: Int
        init(base: UnsafeMutableRawPointer, size: Int) { self.base = base; self.size = size }
        deinit { munmap(base, size) }
    }
}

/// Video → GIF / APNG / animated HEIC, and video → numbered image sequence.
enum FrameExporter {
    struct Frame {
        var image: CGImage
        var time: Double
    }

    /// Decodes frames at `fps` scaled to `maxWidth` using the hardware decoder + Core Image.
    static func frames(asset: AVAsset, fps: Double, maxWidth: Int?, range: CMTimeRange?, control: JobControl,
                       progress: (Double) -> Void, body: (Frame) throws -> Void) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw TranscodeError.readerFailed("no video track")
        }
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "") }
        let (rot, mirrored) = MediaAnalyzer.rotationOf(transform)
        let orientation = ProcessingPlan.orientation(rotation: rot, mirrored: mirrored)
        let displayW = rot % 180 == 0 ? size.width : size.height
        let scale = maxWidth.map { min(1, CGFloat($0) / max(1, displayW)) } ?? 1
        let ctx = FrameProcessor.sharedContext
        let step = 1 / max(0.5, fps)
        var next = range?.start.seconds ?? 0
        let start = next
        let total = range?.duration.seconds ?? duration
        while let s = out.copyNextSampleBuffer() {
            try control.checkpoint()
            let t = CMSampleBufferGetPresentationTimeStamp(s).seconds
            guard t + 1e-4 >= next, let pb = CMSampleBufferGetImageBuffer(s) else { continue }
            next += step
            while next <= t { next += step }
            var img = CIImage(cvPixelBuffer: pb).oriented(orientation)
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
            if scale < 0.999 {
                img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
                img = img.cropped(to: CGRect(x: 0, y: 0, width: floor(img.extent.width), height: floor(img.extent.height)))
            }
            guard let cg = ctx.createCGImage(img, from: img.extent, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { continue }
            try body(Frame(image: cg, time: t - start))
            progress(total > 0 ? (t - start) / total : 0)
        }
        if reader.status == .failed { throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "") }
    }

    static func animation(asset: AVAsset, to output: URL, settings: AnimationSettings, range: CMTimeRange?,
                          control: JobControl, progress: (Double) -> Void) async throws -> Int64 {
        let spool = try FrameSpool()
        try await frames(asset: asset, fps: settings.fps, maxWidth: settings.maxWidth, range: range, control: control,
                         progress: progress) { frame in try spool.append(frame.image) }
        let images = try spool.images()
        guard !images.isEmpty else { throw TranscodeError.readerFailed("no frames") }
        guard let dest = CGImageDestinationCreateWithURL(output as CFURL, settings.format.utType.identifier as CFString, images.count, nil)
        else { throw TranscodeError.imageFailed("\(settings.format.displayName) isn't writable on this Mac") }
        let delay = 1 / settings.fps
        let loop = settings.loopForever ? 0 : 1
        let fileProps: [CFString: Any]
        let frameProps: [CFString: Any]
        switch settings.format {
        case .gif:
            fileProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loop]]
            frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]]
        case .png:
            fileProps = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: loop]]
            frameProps = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay]]
        default:
            fileProps = [kCGImagePropertyHEICSDictionary: [kCGImagePropertyHEICSLoopCount: loop]]
            frameProps = [kCGImagePropertyHEICSDictionary: [kCGImagePropertyHEICSDelayTime: delay],
                          kCGImageDestinationLossyCompressionQuality: settings.quality]
        }
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        for img in images { CGImageDestinationAddImage(dest, img, frameProps as CFDictionary) }
        try control.checkpoint()
        guard CGImageDestinationFinalize(dest) else { throw TranscodeError.imageFailed("animation encode failed") }
        return fileSize(output)
    }

    /// Writes zero-padded frames into `folder`. Returns total bytes.
    static func sequence(asset: AVAsset, to folder: URL, baseName: String, settings: EncodeSettings, fps: Double,
                         range: CMTimeRange?, control: JobControl, progress: (Double) -> Void) async throws -> Int64 {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let assetDuration = try await asset.load(.duration).seconds
        let duration = range?.duration.seconds ?? assetDuration
        let expected = duration * fps
        let digits = max(4, String(expected.isFinite ? Int(min(max(0, expected), 1e9)) + 1 : 1).count)
        var index = 0
        var total: Int64 = 0
        try await frames(asset: asset, fps: fps, maxWidth: settings.image.maxPixelSize, range: range, control: control,
                         progress: progress) { frame in
            index += 1
            let name = "\(baseName)_\(String(format: "%0\(digits)d", index)).\(settings.image.format.fileExtension)"
            let url = folder.appendingPathComponent(name)
            try ImagePipeline.write(frame.image, to: url, format: settings.image.format, quality: settings.image.quality)
            total += fileSize(url)
        }
        return total
    }
}
