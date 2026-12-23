import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// ML frame interpolation ("AI frame rate conversion") with `VTFrameRateConversion`.
///
/// Chosen over `VTLowLatencyFrameInterpolation` because it accepts arbitrary phases (needed for e.g.
/// 24 → 60 fps, phases 0.4 / 0.8), handles up to 8192×4320 (low-latency: 1920×1080 max, phases limited
/// to a 2ⁿ grid) and has a quality mode. Optical flow is computed internally (`usePrecomputedFlow: false`).
/// Model ships with macOS: no download, no network, no permission. Works in `RGhA` (half-float RGB)
/// internally; callers pass/receive their own format (420v / 420f / x420 / BGRA …).
///
/// Not thread-safe: use one instance from one thread (or serial queue) at a time.
public final class FrameInterpolator: @unchecked Sendable {
    public static var isSupported: Bool { VTFrameRateConversionConfiguration.isSupported }

    public static func isSupported(width: Int, height: Int) -> Bool {
        isSupported && configuration(width: width, height: height, prioritizeQuality: false) != nil
    }

    public let width: Int
    public let height: Int
    public let prioritizesQuality: Bool

    private let processor = VTFrameProcessor()
    private let converter: EnhanceConverter
    private let sourcePool: EnhancePool
    private let destinationPool: EnhancePool
    private let processorFormat: OSType
    private let outputPools = EnhancePoolCache()
    // Last pair, so a sequential call (a == previous b) skips one conversion and tells VT it's sequential.
    private var lastFrom: (buffer: CVPixelBuffer, converted: CVPixelBuffer, time: CMTime)?
    private var lastTo: (buffer: CVPixelBuffer, converted: CVPixelBuffer, time: CMTime)?

    /// - Parameter prioritizeQuality: `.quality` prioritisation (~40 fps at 1080p on M5 Pro vs ~64 fps normal).
    public init(width: Int, height: Int, prioritizeQuality: Bool = false) throws {
        guard Self.isSupported else { throw EnhanceError.unsupported("frame rate conversion") }
        guard let config = Self.configuration(width: width, height: height, prioritizeQuality: prioritizeQuality) else {
            throw EnhanceError.unsupported("frame rate conversion for \(width)×\(height)")
        }
        guard let format = config.supportedPixelFormats.first else {
            throw EnhanceError.unsupported("no pixel format for frame rate conversion")
        }
        self.width = width
        self.height = height
        prioritizesQuality = prioritizeQuality
        processorFormat = format
        converter = try EnhanceConverter()
        sourcePool = try EnhancePool(processorAttributes: config.sourcePixelBufferAttributes, format: format,
                                     width: width, height: height)
        destinationPool = try EnhancePool(processorAttributes: config.destinationPixelBufferAttributes, format: format,
                                          width: width, height: height)
        do { try processor.startSession(configuration: config) } catch {
            throw EnhanceError.unsupported("frame rate conversion session: \(error.localizedDescription)")
        }
    }

    deinit { processor.endSession() }

    /// Forget the previous pair (after a seek / discontinuity).
    public func reset() {
        lastFrom = nil
        lastTo = nil
    }

    /// Presentation time of an interpolated frame at `phase` between two source times.
    public static func time(at phase: Float, from a: CMTime, to b: CMTime) -> CMTime {
        let d = CMTimeSubtract(b, a)
        return CMTimeAdd(a, CMTimeMultiplyByFloat64(d, multiplier: Float64(phase)))
    }

    /// Synthesises frames between `a` (phase 0) and `b` (phase 1) at each `phases` value (0 < p < 1),
    /// returned in the same order, with `a`'s pixel format and colour tags.
    public func interpolate(from a: CVPixelBuffer, to b: CVPixelBuffer, phases: [Float],
                            times: (from: CMTime, to: CMTime)) throws -> [CVPixelBuffer] {
        guard !phases.isEmpty else { return [] }
        guard phases.allSatisfy({ $0 > 0 && $0 < 1 }) else {
            throw EnhanceError.invalidInput("interpolation phases must be in (0, 1): \(phases)")
        }
        for buf in [a, b] {
            let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
            guard w == width, h == height else {
                throw EnhanceError.invalidInput("frame is \(w)×\(h), interpolator configured for \(width)×\(height)")
            }
        }

        let mode: VTFrameRateConversionParameters.SubmissionMode
        let ca: CVPixelBuffer, cb: CVPixelBuffer
        if let f = lastFrom, let t = lastTo, f.buffer === a, t.buffer === b, f.time == times.from, t.time == times.to {
            mode = .sequentialReferencesUnchanged
            ca = f.converted
            cb = t.converted
        } else if let t = lastTo, t.buffer === a, t.time == times.from {
            mode = .sequential
            ca = t.converted
            cb = try converter.convert(b, using: sourcePool)
        } else {
            mode = .random
            ca = try converter.convert(a, using: sourcePool)
            cb = try converter.convert(b, using: sourcePool)
        }

        let destinations = try phases.map { p -> VTFrameProcessorFrame in
            try makeFrame(try destinationPool.make(), Self.time(at: p, from: times.from, to: times.to))
        }
        guard let params = VTFrameRateConversionParameters(
            sourceFrame: try makeFrame(ca, times.from), nextFrame: try makeFrame(cb, times.to), opticalFlow: nil,
            interpolationPhase: phases, submissionMode: mode, destinationFrames: destinations) else {
            throw EnhanceError.invalidInput("frame rate conversion parameters")
        }
        try processor.processAndWait(params, what: "frame interpolation")
        lastFrom = (a, ca, times.from)
        lastTo = (b, cb, times.to)

        let callerFormat = CVPixelBufferGetPixelFormatType(a)
        if callerFormat == processorFormat {
            return destinations.map { d in
                EnhanceAttachments.copyColor(from: a, to: d.buffer)
                return d.buffer
            }
        }
        let pool = try outputPools.pool(format: callerFormat, width: width, height: height)
        return try destinations.map { try converter.convert($0.buffer, using: pool, colorReference: a) }
    }

    private static func configuration(width: Int, height: Int, prioritizeQuality: Bool) -> VTFrameRateConversionConfiguration? {
        VTFrameRateConversionConfiguration(
            frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
            qualityPrioritization: prioritizeQuality ? .quality : .normal,
            revision: VTFrameRateConversionConfiguration.defaultRevision)
    }
}
