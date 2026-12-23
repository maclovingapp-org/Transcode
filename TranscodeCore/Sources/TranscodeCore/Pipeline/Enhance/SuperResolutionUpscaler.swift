import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// ML super-resolution ("AI upscale") on top of VideoToolbox frame processors.
///
/// Two engines:
/// - `.lowLatency` (default) — `VTLowLatencySuperResolutionScaler`. Model ships inside macOS
///   (VideoProcessing.framework), so it needs no download, no network and no permission. 2× and 4×
///   (also 1.5×, not exposed). The processor itself only takes small sources (2×: ≤ 960 px per side and
///   ≤ 921 600 px; 4×: ≤ 480 px / 230 400 px on macOS 27), so larger frames are split into overlapping
///   tiles that are upscaled independently and stitched (the processor is stateless, so tiles are exact).
///   Works in 8-bit `420v` internally; other formats are converted in and out.
/// - `.fullQuality` — `VTSuperResolutionScaler` (temporal, uses the previous frame). 4× only, source
///   ≤ 1920×1080, `RGhA` (half float) internally, roughly 100× slower. Its model is an OS-managed
///   MobileAsset (~66 MB, `com.apple.videoeffect.VSR`) that may need downloading first; see
///   `modelStatus` / `downloadModel`. The download is performed by system daemons, not by this process.
///
/// Not thread-safe: use one instance from one thread (or serial queue) at a time.
public final class SuperResolutionUpscaler: @unchecked Sendable {
    public enum Engine: Sendable, Hashable {
        case lowLatency
        case fullQuality
    }

    public let engine: Engine
    public let inputWidth: Int
    public let inputHeight: Int
    public let scale: Int
    public var outputWidth: Int { inputWidth * scale }
    public var outputHeight: Int { inputHeight * scale }
    /// Number of processor invocations per frame (1 = no tiling).
    public var tilesPerFrame: Int { tiling.map { $0.xs.count * $0.ys.count } ?? 1 }

    private let processor = VTFrameProcessor()
    private let converter: EnhanceConverter
    private let outputPools = EnhancePoolCache()
    private let sourcePool: EnhancePool
    private let destinationPool: EnhancePool
    private let processorFormat: OSType
    private let tiling: TileLayout?
    /// Full-frame 420v staging buffers for the tiled path.
    private var fullInputPool: EnhancePool?
    private var fullOutputPool: EnhancePool?
    // Temporal state for `.fullQuality`.
    private var previousSource: CVPixelBuffer?
    private var previousOutput: CVPixelBuffer?
    private var previousTime: CMTime = .invalid

    // MARK: Capability queries

    /// Scales offered by the default (low-latency) engine on this Mac.
    public static var supportedScales: [Int] {
        [2, 4].filter { isSupported(scale: $0) }
    }

    public static func isSupported(scale: Int) -> Bool { isSupported(scale: scale, engine: .lowLatency) }

    public static func isSupported(scale: Int, engine: Engine) -> Bool {
        switch engine {
        case .lowLatency:
            guard VTLowLatencySuperResolutionScalerConfiguration.isSupported else { return false }
            return lowLatencyScales.contains(Float(scale))
        case .fullQuality:
            guard VTSuperResolutionScalerConfiguration.isSupported else { return false }
            return VTSuperResolutionScalerConfiguration.supportedScaleFactors.contains(scale)
        }
    }

    /// Whether a source of this size can be upscaled (the low-latency engine tiles, so most sizes work).
    public static func isSupported(width: Int, height: Int, scale: Int, engine: Engine = .lowLatency) -> Bool {
        guard isSupported(scale: scale, engine: engine), width > 0, height > 0 else { return false }
        switch engine {
        case .lowLatency:
            guard width * scale <= 16384, height * scale <= 16384 else { return false }
            return TileLayout.make(width: width, height: height, scale: scale) != nil
        case .fullQuality:
            return fullQualityConfiguration(width: width, height: height, scale: scale) != nil
        }
    }

    /// Model availability. Always `.ready` for `.lowLatency` (model is part of macOS).
    public static func modelStatus(engine: Engine, width: Int = 1920, height: Int = 1080, scale: Int = 4) -> EnhanceModelStatus {
        switch engine {
        case .lowLatency:
            return isSupported(scale: scale, engine: .lowLatency) ? .ready : .unsupported
        case .fullQuality:
            guard let c = fullQualityConfiguration(width: width, height: height, scale: scale) else { return .unsupported }
            switch c.configurationModelStatus {
            case .ready: return .ready
            case .downloading: return .downloading(fraction: Double(c.configurationModelPercentageAvailable))
            case .downloadRequired: return .downloadRequired
            @unknown default: return .downloadRequired
            }
        }
    }

    /// Asks the OS to download the `.fullQuality` model (MobileAsset, fetched by system daemons — the
    /// app process makes no network connection and needs no entitlement). Returns when ready.
    /// Apple recommends doing this only with the user's awareness (it's ~66 MB).
    public static func downloadModel(width: Int = 1920, height: Int = 1080, scale: Int = 4) async throws {
        guard let c = fullQualityConfiguration(width: width, height: height, scale: scale) else {
            throw EnhanceError.unsupported("super resolution \(scale)× for \(width)×\(height)")
        }
        if c.configurationModelStatus == .ready { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            c.downloadConfigurationModel { error in
                if let error { cont.resume(throwing: EnhanceError.modelNotReady(error.localizedDescription)) } else { cont.resume() }
            }
        }
    }

    // MARK: Init

    public convenience init(width: Int, height: Int, scale: Int) throws {
        try self.init(width: width, height: height, scale: scale, engine: .lowLatency)
    }

    public init(width: Int, height: Int, scale: Int, engine: Engine) throws {
        guard Self.isSupported(scale: scale, engine: engine) else {
            throw EnhanceError.unsupported("super resolution \(scale)×")
        }
        guard width > 0, height > 0 else { throw EnhanceError.invalidInput("\(width)×\(height)") }
        self.engine = engine
        inputWidth = width
        inputHeight = height
        self.scale = scale
        converter = try EnhanceConverter()

        switch engine {
        case .lowLatency:
            guard width * scale <= 16384, height * scale <= 16384,
                  let layout = TileLayout.make(width: width, height: height, scale: scale) else {
                throw EnhanceError.unsupported("low-latency super resolution \(scale)× for \(width)×\(height)")
            }
            let config = VTLowLatencySuperResolutionScalerConfiguration(
                frameWidth: layout.tileWidth, frameHeight: layout.tileHeight, scaleFactor: Float(scale))
            guard let format = config.supportedPixelFormats.first(where: { $0 == EnhanceFormats.yuv420v })
                ?? config.supportedPixelFormats.first else {
                throw EnhanceError.unsupported("no pixel format for low-latency super resolution")
            }
            processorFormat = format
            sourcePool = try EnhancePool(processorAttributes: config.sourcePixelBufferAttributes, format: format,
                                         width: layout.tileWidth, height: layout.tileHeight)
            destinationPool = try EnhancePool(processorAttributes: config.destinationPixelBufferAttributes, format: format,
                                              width: layout.tileWidth * scale, height: layout.tileHeight * scale)
            tiling = layout.isSingleTile ? nil : layout
            do { try processor.startSession(configuration: config) } catch {
                throw EnhanceError.unsupported("low-latency super resolution session: \(error.localizedDescription)")
            }

        case .fullQuality:
            guard let config = Self.fullQualityConfiguration(width: width, height: height, scale: scale) else {
                throw EnhanceError.unsupported("super resolution \(scale)× for \(width)×\(height) (max 1920×1080)")
            }
            guard config.configurationModelStatus == .ready else {
                throw EnhanceError.modelNotReady("super resolution model status \(config.configurationModelStatus.rawValue)")
            }
            guard let format = config.supportedPixelFormats.first else {
                throw EnhanceError.unsupported("no pixel format for super resolution")
            }
            processorFormat = format
            sourcePool = try EnhancePool(processorAttributes: config.sourcePixelBufferAttributes, format: format,
                                         width: width, height: height)
            destinationPool = try EnhancePool(processorAttributes: config.destinationPixelBufferAttributes, format: format,
                                              width: width * scale, height: height * scale)
            tiling = nil
            // The OS can report the model `.ready` and still fail to load it (e.g. a stale compiled-model
            // cache gives VTFrameProcessorUnknownError -19730), so a failed start means "model not usable
            // right now", not "unsupported on this Mac".
            do { try processor.startSession(configuration: config) } catch {
                throw EnhanceError.modelNotReady("super resolution session: \(error.localizedDescription)")
            }
        }
    }

    deinit { processor.endSession() }

    /// Forget temporal history (call after a seek / edit point). Only matters for `.fullQuality`.
    public func reset() {
        previousSource = nil
        previousOutput = nil
        previousTime = .invalid
    }

    // MARK: Upscale

    /// Upscales one frame. Output has the input's pixel format and colour tags, and `scale×` its size.
    public func upscale(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) throws -> CVPixelBuffer {
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        guard w == inputWidth, h == inputHeight else {
            throw EnhanceError.invalidInput("frame is \(w)×\(h), upscaler configured for \(inputWidth)×\(inputHeight)")
        }
        let callerFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let result: CVPixelBuffer
        switch engine {
        case .lowLatency:
            result = try tiling.map { try upscaleTiled(pixelBuffer, layout: $0, time: presentationTime) }
                ?? upscaleWhole(pixelBuffer, time: presentationTime)
        case .fullQuality:
            result = try upscaleTemporal(pixelBuffer, time: presentationTime)
        }
        if CVPixelBufferGetPixelFormatType(result) == callerFormat {
            EnhanceAttachments.copyColor(from: pixelBuffer, to: result)
            return result
        }
        let pool = try outputPools.pool(format: callerFormat, width: outputWidth, height: outputHeight)
        return try converter.convert(result, using: pool, colorReference: pixelBuffer)
    }

    private func upscaleWhole(_ input: CVPixelBuffer, time: CMTime) throws -> CVPixelBuffer {
        let src = try converter.convert(input, using: sourcePool)
        let dst = try destinationPool.make()
        try run(source: src, destination: dst, time: time)
        return dst
    }

    private func upscaleTiled(_ input: CVPixelBuffer, layout: TileLayout, time: CMTime) throws -> CVPixelBuffer {
        // Full-frame 420v copy of the input that the CPU can slice.
        let full: CVPixelBuffer
        if CVPixelBufferGetPixelFormatType(input) == processorFormat {
            full = input
        } else {
            if fullInputPool == nil {
                fullInputPool = try EnhancePool(format: processorFormat, width: inputWidth, height: inputHeight)
            }
            full = try converter.convert(input, using: fullInputPool!)
        }
        if fullOutputPool == nil {
            fullOutputPool = try EnhancePool(format: processorFormat, width: outputWidth, height: outputHeight)
        }
        let out = try fullOutputPool!.make()
        let s = scale
        for (iy, ty) in layout.ys.enumerated() {
            for (ix, tx) in layout.xs.enumerated() {
                let tile = try sourcePool.make()
                EnhanceAttachments.copyColor(from: input, to: tile)
                EnhancePlanes.copy420(from: full, x: tx, y: ty, to: tile, x: 0, y: 0,
                                      width: layout.tileWidth, height: layout.tileHeight)
                let up = try destinationPool.make()
                try run(source: tile, destination: up, time: time)
                // Keep only this tile's share (cut in the middle of each overlap).
                let x0 = layout.cutsX[ix], x1 = layout.cutsX[ix + 1]
                let y0 = layout.cutsY[iy], y1 = layout.cutsY[iy + 1]
                EnhancePlanes.copy420(from: up, x: (x0 - tx) * s, y: (y0 - ty) * s, to: out, x: x0 * s, y: y0 * s,
                                      width: (x1 - x0) * s, height: (y1 - y0) * s)
            }
        }
        return out
    }

    private func run(source: CVPixelBuffer, destination: CVPixelBuffer, time: CMTime) throws {
        let params = VTLowLatencySuperResolutionScalerParameters(
            sourceFrame: try makeFrame(source, time), destinationFrame: try makeFrame(destination, time))
        try processor.processAndWait(params, what: "super resolution")
    }

    private func upscaleTemporal(_ input: CVPixelBuffer, time: CMTime) throws -> CVPixelBuffer {
        let src = try converter.convert(input, using: sourcePool)
        let dst = try destinationPool.make()
        let sequential = previousSource != nil && previousTime.isValid && time.isValid && time > previousTime
        var prev: VTFrameProcessorFrame?
        var prevOut: VTFrameProcessorFrame?
        if sequential, let ps = previousSource, let po = previousOutput {
            prev = try makeFrame(ps, previousTime)
            prevOut = try makeFrame(po, previousTime)
        }
        guard let params = VTSuperResolutionScalerParameters(
            sourceFrame: try makeFrame(src, time), previousFrame: prev, previousOutputFrame: prevOut, opticalFlow: nil,
            submissionMode: sequential ? .sequential : .random, destinationFrame: try makeFrame(dst, time)) else {
            throw EnhanceError.invalidInput("super resolution parameters")
        }
        try processor.processAndWait(params, what: "super resolution")
        previousSource = src
        previousOutput = dst
        previousTime = time
        return dst
    }

    // MARK: Helpers

    private static var lowLatencyScales: [Float] {
        if #available(macOS 27.0, *) {
            return VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors
        }
        // macOS 26: probe with a small frame every scale accepts.
        return VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: 320, frameHeight: 180)
    }

    private static func fullQualityConfiguration(width: Int, height: Int, scale: Int) -> VTSuperResolutionScalerConfiguration? {
        guard VTSuperResolutionScalerConfiguration.isSupported,
              VTSuperResolutionScalerConfiguration.supportedScaleFactors.contains(scale) else { return nil }
        return VTSuperResolutionScalerConfiguration(
            frameWidth: width, frameHeight: height, scaleFactor: scale, inputType: .video, usePrecomputedFlow: false,
            qualityPrioritization: .normal, revision: VTSuperResolutionScalerConfiguration.defaultRevision)
    }
}

/// Overlapping tile grid for the size-limited low-latency scaler.
struct TileLayout: Sendable, Hashable {
    var tileWidth: Int
    var tileHeight: Int
    /// Tile origins (source pixels, even).
    var xs: [Int]
    var ys: [Int]
    /// Stitch boundaries: tile i owns [cuts[i], cuts[i+1]).
    var cutsX: [Int]
    var cutsY: [Int]
    var isSingleTile: Bool { xs.count == 1 && ys.count == 1 }

    /// Source pixels of overlap between neighbouring tiles (half of it is discarded on each side).
    static let overlap = 48

    static func make(width: Int, height: Int, scale: Int) -> TileLayout? {
        let s = Float(scale)
        var maxDim = Int.max, maxPixels = Int.max
        if #available(macOS 27.0, *) {
            maxDim = VTLowLatencySuperResolutionScalerConfiguration.maximumDimension(forSpatialScaleFactor: s) ?? Int.max
            maxPixels = VTLowLatencySuperResolutionScalerConfiguration.maximumPixelCount(forSpatialScaleFactor: s) ?? Int.max
        }
        let minDims = VTLowLatencySuperResolutionScalerConfiguration.minimumDimensions
        let minW = Int(minDims?.width ?? 96), minH = Int(minDims?.height ?? 96)

        func fits(_ tw: Int, _ th: Int) -> Bool {
            tw <= maxDim && th <= maxDim && tw * th <= maxPixels
                && VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: tw, frameHeight: th).contains(s)
        }
        // Whole frame in one go when allowed (any size, even odd).
        if fits(width, height) {
            return TileLayout(tileWidth: width, tileHeight: height, xs: [0], ys: [0], cutsX: [0, width], cutsY: [0, height])
        }
        guard width % 2 == 0, height % 2 == 0 else { return nil }
        var best: (n: Int, pixels: Int, tw: Int, th: Int, nx: Int, ny: Int)?
        for nx in 1...24 {
            guard let tw = tileSize(length: width, count: nx), tw >= minW else { continue }
            for ny in 1...24 {
                guard let th = tileSize(length: height, count: ny), th >= minH else { continue }
                guard fits(tw, th) else { continue }
                let n = nx * ny, px = n * tw * th
                if best == nil || n < best!.n || (n == best!.n && px < best!.pixels) {
                    best = (n, px, tw, th, nx, ny)
                }
                break // more rows only adds tiles
            }
        }
        guard let b = best else { return nil }
        let (xs, cx) = positions(length: width, tile: b.tw, count: b.nx)
        let (ys, cy) = positions(length: height, tile: b.th, count: b.ny)
        return TileLayout(tileWidth: b.tw, tileHeight: b.th, xs: xs, ys: ys, cutsX: cx, cutsY: cy)
    }

    /// Even tile size so `count` tiles cover `length` with at least `overlap` between neighbours.
    static func tileSize(length: Int, count: Int) -> Int? {
        if count == 1 { return length }
        let raw = (length + (count - 1) * overlap + count - 1) / count
        let even = (raw + 1) & ~1
        return even < length ? even : nil
    }

    static func positions(length: Int, tile: Int, count: Int) -> (origins: [Int], cuts: [Int]) {
        guard count > 1 else { return ([0], [0, length]) }
        let span = Double(length - tile)
        let origins = (0..<count).map { i -> Int in
            let p = Int((span * Double(i) / Double(count - 1)).rounded())
            return min(length - tile, p & ~1)
        }
        var cuts = [0]
        for i in 1..<count {
            let mid = (origins[i] + origins[i - 1] + tile) / 2
            cuts.append(mid & ~1)
        }
        cuts.append(length)
        return (origins, cuts)
    }
}
