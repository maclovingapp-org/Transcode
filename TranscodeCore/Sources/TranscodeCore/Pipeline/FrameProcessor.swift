import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Metal

/// Target colour description for encoded output.
public struct ColorTags: Sendable, Hashable {
    public var primaries: String
    public var transfer: String
    public var matrix: String

    public static let bt709 = ColorTags(
        primaries: kCVImageBufferColorPrimaries_ITU_R_709_2 as String,
        transfer: kCVImageBufferTransferFunction_ITU_R_709_2 as String,
        matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    public static let bt2020SDR = ColorTags(
        primaries: kCVImageBufferColorPrimaries_ITU_R_2020 as String,
        transfer: kCVImageBufferTransferFunction_ITU_R_709_2 as String,
        matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
    public static let hlg = ColorTags(
        primaries: kCVImageBufferColorPrimaries_ITU_R_2020 as String,
        transfer: kCVImageBufferTransferFunction_ITU_R_2100_HLG as String,
        matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
    public static let pq = ColorTags(
        primaries: kCVImageBufferColorPrimaries_ITU_R_2020 as String,
        transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String,
        matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
    public static let displayP3 = ColorTags(
        primaries: kCVImageBufferColorPrimaries_P3_D65 as String,
        transfer: kCVImageBufferTransferFunction_ITU_R_709_2 as String,
        matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)

    public var isHDR: Bool {
        transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
            || transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    var cgColorSpace: CGColorSpace {
        let name: CFString
        switch self {
        case .hlg: name = CGColorSpace.itur_2100_HLG
        case .pq: name = CGColorSpace.itur_2100_PQ
        case .bt2020SDR: name = CGColorSpace.itur_2020
        case .displayP3: name = CGColorSpace.displayP3
        default: name = CGColorSpace.itur_709
        }
        return CGColorSpace(name: name) ?? CGColorSpaceCreateDeviceRGB()
    }

    func apply(to buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries as CFString, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer as CFString, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix as CFString, .shouldPropagate)
    }
}

/// Everything the processor does to a frame, resolved from settings + source geometry.
public struct ProcessingPlan: Sendable, Hashable {
    /// Orientations to bake, applied in order (source transform, user rotation, flips).
    public var orientations: [CGImagePropertyOrientation] = []
    /// Crop rect in display space, top-left origin. nil = none.
    public var crop: CGRect? = nil
    public var deinterlace = false
    public var denoise = 0.0
    public var sharpen = 0.0
    public var grayscale = false
    public var toneMapToSDR = false
    public var sourceHeadroom: Float = 4
    /// Size of the picture after scaling (inside the output frame).
    public var pictureWidth = 0
    public var pictureHeight = 0
    public var outputWidth = 0
    public var outputHeight = 0
    public var fill: ResolutionRule.Fill = .letterbox
    public var scaler: Scaler = .lanczos
    public var burnInSubtitles = false
    public var watermark: WatermarkSettings? = nil
    /// Fade from/to black, seconds of output time; `fadeTotal` is the output duration.
    public var fadeIn = 0.0
    public var fadeOut = 0.0
    public var fadeTotal = 0.0

    public init() {}

    var hasFade: Bool { (fadeIn > 0 || fadeOut > 0) && fadeTotal > 0 }

    public static func orientation(rotation: Int, mirrored: Bool) -> CGImagePropertyOrientation {
        switch (((rotation % 360) + 360) % 360, mirrored) {
        case (90, false): .right
        case (180, false): .down
        case (270, false): .left
        case (0, true): .upMirrored
        case (90, true): .leftMirrored
        case (180, true): .downMirrored
        case (270, true): .rightMirrored
        default: .up
        }
    }
}

/// Core Image + Metal frame processor. One render per frame, into IOSurface-backed pool buffers.
public final class FrameProcessor: @unchecked Sendable {
    public let plan: ProcessingPlan
    let context: CIContext
    let outputTags: ColorTags
    private let outputColorSpace: CGColorSpace
    private var pool: CVPixelBufferPool?
    private let outputFormat: OSType
    private let hasToneMapFilter: Bool
    private lazy var watermarkImage: CIImage? = plan.watermark.flatMap {
        Watermark.image($0, frameWidth: plan.outputWidth, frameHeight: plan.outputHeight)
    }

    /// Shared Metal-backed context. CIContext is thread-safe; one per process keeps caches warm.
    public static let sharedContext: CIContext = {
        let options: [CIContextOption: Any] = [
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            .name: "Transcode",
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()

    init(plan: ProcessingPlan, outputFormat: OSType, outputTags: ColorTags, pool: CVPixelBufferPool?) {
        self.plan = plan
        self.outputFormat = outputFormat
        self.outputTags = outputTags
        outputColorSpace = outputTags.cgColorSpace
        context = FrameProcessor.sharedContext
        self.pool = pool
        hasToneMapFilter = CIFilter(name: "CIToneMapHeadroom") != nil
    }

    private func makePoolIfNeeded() throws -> CVPixelBufferPool {
        if let pool { return pool }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: outputFormat,
            kCVPixelBufferWidthKey: plan.outputWidth,
            kCVPixelBufferHeightKey: plan.outputHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var p: CVPixelBufferPool?
        let poolAttrs = [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary
        guard CVPixelBufferPoolCreate(nil, poolAttrs, attrs as CFDictionary, &p) == kCVReturnSuccess, let p else {
            throw TranscodeError.invalidSettings("couldn't allocate a \(plan.outputWidth)×\(plan.outputHeight) frame pool")
        }
        pool = p
        return p
    }

    /// Builds the filter graph for a source frame (no rendering happens here). `time` is output seconds, for fades.
    public func image(for source: CIImage, overlay: CIImage? = nil, time: Double? = nil) -> CIImage {
        var img = source
        let p = plan

        if p.deinterlace {
            // Vertical 1-2-1 blend: removes combing from interlaced fields on the GPU.
            let weights = CIVector(values: [0, 0.25, 0, 0, 0.5, 0, 0, 0.25, 0], count: 9)
            img = img.clampedToExtent()
                .applyingFilter("CIConvolution3X3", parameters: ["inputWeights": weights, "inputBias": 0])
                .cropped(to: source.extent)
        }

        for o in p.orientations where o != .up { img = img.oriented(o) }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))

        if let crop = p.crop {
            let h = img.extent.height
            let r = CGRect(x: crop.minX, y: h - crop.maxY, width: crop.width, height: crop.height).integral
            img = img.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        }

        if p.denoise > 0 {
            img = img.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.01 + 0.04 * p.denoise, "inputSharpness": 0.4,
            ])
        }

        if p.grayscale {
            img = img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        }

        if p.toneMapToSDR {
            if hasToneMapFilter {
                img = img.applyingFilter("CIToneMapHeadroom", parameters: [
                    "inputSourceHeadroom": p.sourceHeadroom, "inputTargetHeadroom": 1,
                ])
            }
        }

        img = scale(img)

        if p.sharpen > 0 {
            img = img.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: 0.2 + 0.7 * p.sharpen, kCIInputRadiusKey: 1.5,
            ])
        }

        let outRect = CGRect(x: 0, y: 0, width: p.outputWidth, height: p.outputHeight)
        // Centre picture in the output frame (letterbox / pillarbox) over black.
        let dx = ((CGFloat(p.outputWidth) - img.extent.width) / 2).rounded()
        let dy = ((CGFloat(p.outputHeight) - img.extent.height) / 2).rounded()
        img = img.transformed(by: CGAffineTransform(translationX: dx - img.extent.minX, y: dy - img.extent.minY))
        if let mark = watermarkImage { img = mark.composited(over: img) }
        if let overlay { img = overlay.composited(over: img) }
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: outRect)
        img = img.composited(over: black).cropped(to: outRect)
        if p.hasFade, let t = time {
            var g = 1.0
            if p.fadeIn > 0 { g = min(g, max(0, t / p.fadeIn)) }
            if p.fadeOut > 0 { g = min(g, max(0, (p.fadeTotal - t) / p.fadeOut)) }
            if g < 0.999 {
                let v = CGFloat(g)
                img = img.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: v, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: v, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: v, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                ])
            }
        }
        return img
    }

    private func scale(_ input: CIImage) -> CIImage {
        let p = plan
        let w = input.extent.width, h = input.extent.height
        guard w > 0, h > 0, p.pictureWidth > 0, p.pictureHeight > 0 else { return input }
        let tw = CGFloat(p.pictureWidth), th = CGFloat(p.pictureHeight)
        if abs(tw - w) < 0.5 && abs(th - h) < 0.5 { return input }
        let sy = th / h
        let aspect = (tw / w) / sy
        let name = p.scaler == .lanczos ? "CILanczosScaleTransform" : "CIBicubicScaleTransform"
        let scaled = input.clampedToExtent().applyingFilter(name, parameters: [
            kCIInputScaleKey: sy, kCIInputAspectRatioKey: aspect,
        ])
        return scaled.cropped(to: CGRect(x: 0, y: 0, width: tw, height: th))
    }

    /// Renders a processed frame into a fresh pool buffer ready for the encoder.
    func process(_ buffer: CVPixelBuffer, overlay: CIImage? = nil, time: Double? = nil) throws -> CVPixelBuffer {
        let pool = try makePoolIfNeeded()
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else {
            throw TranscodeError.writerFailed("frame pool exhausted")
        }
        outputTags.apply(to: out)
        let img = image(for: CIImage(cvPixelBuffer: buffer), overlay: overlay, time: time)
        context.render(img, to: out, bounds: CGRect(x: 0, y: 0, width: plan.outputWidth, height: plan.outputHeight),
                       colorSpace: outputColorSpace)
        return out
    }

    /// Renders a processed frame for on-screen preview (sRGB / extended display).
    public func previewImage(for buffer: CVPixelBuffer) -> CGImage? {
        let img = image(for: CIImage(cvPixelBuffer: buffer))
        return context.createCGImage(img, from: img.extent, format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    public func previewImage(for source: CIImage) -> CGImage? {
        let img = image(for: source)
        return context.createCGImage(img, from: img.extent, format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}

extension FrameProcessor {
    /// Renders a still (already upright, e.g. from AVAssetImageGenerator) through the job's processing plan,
    /// scaled so the preview stays cheap. Used by the inspector's live preview.
    public static func preview(source: CGImage, processing: ProcessingPlan?, displayWidth: Int) -> CGImage? {
        guard var plan = processing else { return source }
        let s = CGFloat(source.width) / CGFloat(max(1, displayWidth))
        // The generator already applied the source transform.
        if !plan.orientations.isEmpty { plan.orientations.removeFirst() }
        if let c = plan.crop {
            plan.crop = CGRect(x: c.minX * s, y: c.minY * s, width: c.width * s, height: c.height * s)
        }
        let fit = min(1, CGFloat(max(source.width, source.height)) / CGFloat(max(1, max(plan.outputWidth, plan.outputHeight))))
        plan.pictureWidth = Int((CGFloat(plan.pictureWidth) * fit).rounded())
        plan.pictureHeight = Int((CGFloat(plan.pictureHeight) * fit).rounded())
        plan.outputWidth = Int((CGFloat(plan.outputWidth) * fit).rounded())
        plan.outputHeight = Int((CGFloat(plan.outputHeight) * fit).rounded())
        let p = FrameProcessor(plan: plan, outputFormat: PixelFormats.bgra, outputTags: .bt709, pool: nil)
        return p.previewImage(for: CIImage(cgImage: source))
    }
}
