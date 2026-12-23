import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Motion-compensated temporal denoise with `VTTemporalNoiseFilter`, as a streaming filter with look-ahead.
///
/// The processor uses up to `previousFrameCount` (1) past and `nextFrameCount` (2) future reference
/// frames, so `push` returns a frame once its two successors have arrived (latency = 2 frames) and
/// `flush` drains the tail. No ML model download, network or permission involved.
///
/// The filter only accepts *lossless-compressed* bi-planar 4:2:0 formats (`&8v0`, `&8f0`, `&xv0`, `&xf0`);
/// frames are converted in and out with `VTPixelTransferSession` (≈0.5 ms per 1080p frame each way):
/// 420v → &8v0, 420f → &8f0, x420 → &xv0, xf20 → &xf0; other 8-bit formats (BGRA …) go through &8f0 and
/// other high-bit-depth formats through &xf0 (so RGB input is chroma-subsampled once).
/// Output frames have the caller's pixel format and colour tags.
///
/// Not thread-safe: use one instance from one thread (or serial queue) at a time.
public final class TemporalDenoiser: @unchecked Sendable {
    public static var isSupported: Bool { VTTemporalNoiseFilterConfiguration.isSupported }

    public static func isSupported(width: Int, height: Int) -> Bool {
        guard isSupported,
              let maxD = VTTemporalNoiseFilterConfiguration.maximumDimensions,
              let minD = VTTemporalNoiseFilterConfiguration.minimumDimensions else { return isSupported }
        return width >= Int(minD.width) && height >= Int(minD.height)
            && width <= Int(maxD.width) && height <= Int(maxD.height)
    }

    public let width: Int
    public let height: Int
    public let strength: Double
    /// Frames of look-ahead (`push` latency). Known after the first push; 2 on macOS 26/27.
    public private(set) var lookAhead = 2

    private struct Entry {
        var converted: CVPixelBuffer
        var time: CMTime
    }

    private let converter: EnhanceConverter
    private let outputPools = EnhancePoolCache()
    private var processor: VTFrameProcessor?
    private var sourcePool: EnhancePool?
    private var destinationPool: EnhancePool?
    private var callerFormat: OSType?
    private var previousCount = 1
    private var window: [Entry] = []
    /// Index in `window` of the next frame to emit.
    private var cursor = 0
    private var discontinuity = true

    /// - Parameter strength: 0…1 (VT `filterStrength`).
    public init(width: Int, height: Int, strength: Double) throws {
        guard Self.isSupported else { throw EnhanceError.unsupported("temporal noise filter") }
        guard Self.isSupported(width: width, height: height) else {
            throw EnhanceError.unsupported("temporal noise filter for \(width)×\(height)")
        }
        self.width = width
        self.height = height
        self.strength = min(1, max(0, strength))
        converter = try EnhanceConverter()
    }

    deinit { processor?.endSession() }

    /// Compressed format the filter runs in for a given caller format.
    static func processorFormat(for f: OSType) -> OSType {
        switch f {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange
        default:
            EnhanceFormats.isTenBitOrMore(f)
                ? kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange
                : kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange
        }
    }

    private func start(for format: OSType) throws {
        let pf = Self.processorFormat(for: format)
        guard VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats.contains(pf),
              let config = VTTemporalNoiseFilterConfiguration(frameWidth: width, frameHeight: height, sourcePixelFormat: pf) else {
            throw EnhanceError.unsupported("temporal noise filter for \(EnhanceFormats.fourCC(format))")
        }
        let p = VTFrameProcessor()
        do { try p.startSession(configuration: config) } catch {
            throw EnhanceError.unsupported("temporal noise filter session: \(error.localizedDescription)")
        }
        processor = p
        previousCount = max(0, config.previousFrameCount ?? 1)
        lookAhead = max(1, config.nextFrameCount ?? 2)
        sourcePool = try EnhancePool(processorAttributes: config.sourcePixelBufferAttributes, format: pf,
                                     width: width, height: height)
        destinationPool = try EnhancePool(processorAttributes: config.destinationPixelBufferAttributes, format: pf,
                                          width: width, height: height)
        callerFormat = format
    }

    /// Adds a frame (presentation order). Returns the frames that now have their look-ahead, in order.
    public func push(_ pb: CVPixelBuffer, presentationTime: CMTime) throws -> [(CVPixelBuffer, CMTime)] {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard w == width, h == height else {
            throw EnhanceError.invalidInput("frame is \(w)×\(h), denoiser configured for \(width)×\(height)")
        }
        let format = CVPixelBufferGetPixelFormatType(pb)
        if callerFormat == nil { try start(for: format) }
        guard format == callerFormat, let sourcePool else {
            throw EnhanceError.invalidInput("pixel format changed mid-stream (\(EnhanceFormats.fourCC(format)))")
        }
        window.append(Entry(converted: try converter.convert(pb, using: sourcePool), time: presentationTime))
        var out: [(CVPixelBuffer, CMTime)] = []
        while cursor + lookAhead < window.count {
            out.append(try emit(cursor))
            cursor += 1
        }
        trim()
        return out
    }

    /// Emits the remaining frames (with whatever look-ahead exists) and resets for a new sequence.
    public func flush() throws -> [(CVPixelBuffer, CMTime)] {
        var out: [(CVPixelBuffer, CMTime)] = []
        while cursor < window.count {
            out.append(try emit(cursor))
            cursor += 1
        }
        window.removeAll()
        cursor = 0
        discontinuity = true
        return out
    }

    private func emit(_ i: Int) throws -> (CVPixelBuffer, CMTime) {
        guard let processor, let destinationPool, let callerFormat else {
            throw EnhanceError.processingFailed("denoiser not started")
        }
        let e = window[i]
        let prev = window[max(0, i - previousCount)..<i]
        let next = window[(i + 1)..<min(window.count, i + 1 + lookAhead)]
        let filtered: CVPixelBuffer
        if prev.isEmpty && next.isEmpty {
            filtered = e.converted // single-frame sequence: nothing to filter against
        } else {
            let dst = try destinationPool.make()
            guard let params = VTTemporalNoiseFilterParameters(
                sourceFrame: try makeFrame(e.converted, e.time),
                nextFrames: try next.map { try makeFrame($0.converted, $0.time) },
                previousFrames: try prev.map { try makeFrame($0.converted, $0.time) },
                destinationFrame: try makeFrame(dst, e.time),
                filterStrength: Float(strength), hasDiscontinuity: discontinuity) else {
                throw EnhanceError.invalidInput("temporal noise filter parameters")
            }
            try processor.processAndWait(params, what: "temporal denoise")
            discontinuity = false
            filtered = dst
        }
        let pool = try outputPools.pool(format: callerFormat, width: width, height: height)
        return (try converter.convert(filtered, using: pool, colorReference: e.converted), e.time)
    }

    /// Drops frames no longer needed as references.
    private func trim() {
        let drop = cursor - previousCount
        guard drop > 0 else { return }
        window.removeFirst(drop)
        cursor -= drop
    }
}
