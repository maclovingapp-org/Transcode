import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Errors thrown by the AI enhancement building blocks (super resolution, frame interpolation,
/// temporal denoise, voice isolation).
public enum EnhanceError: Error, Sendable, Hashable, LocalizedError {
    /// The processor isn't available on this Mac / OS, or not for these dimensions or this format.
    case unsupported(String)
    /// The processor needs an ML model the OS hasn't downloaded yet (see `SuperResolutionUpscaler.modelStatus`).
    case modelNotReady(String)
    case invalidInput(String)
    case processingFailed(String)
    case allocationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let d): "This enhancement isn't available on this Mac (\(d))."
        case .modelNotReady(let d): "The enhancement model isn't installed yet (\(d))."
        case .invalidInput(let d): "The enhancement got unexpected input (\(d))."
        case .processingFailed(let d): "The enhancement failed (\(d))."
        case .allocationFailed(let d): "Not enough memory for the enhancement (\(d))."
        }
    }
}

/// Status of an on-demand ML model the OS manages (MobileAsset). Only `VTSuperResolutionScaler`
/// has one; the low-latency processors, frame-rate conversion, temporal noise filter and sound
/// isolation models ship inside macOS.
public enum EnhanceModelStatus: Sendable, Hashable {
    case ready
    case downloadRequired
    /// Download in progress; `fraction` is 0…1.
    case downloading(fraction: Double)
    case unsupported
}

// MARK: - Pixel formats

enum EnhanceFormats {
    static let yuv420v = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    static let yuv420f = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    static let yuv420v10 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    static let yuv420f10 = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    static let rgbaHalf = kCVPixelFormatType_64RGBAHalf

    static let tenBitOrMore: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_4444AYpCbCr16, kCVPixelFormatType_64RGBAHalf, kCVPixelFormatType_128RGBAFloat,
        kCVPixelFormatType_64ARGB, kCVPixelFormatType_64RGBALE, kCVPixelFormatType_30RGB,
        kCVPixelFormatType_ARGB2101010LEPacked, kCVPixelFormatType_422YpCbCr10, kCVPixelFormatType_422YpCbCr16,
    ]

    static let fullRangeYUV: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
    ]

    static func isTenBitOrMore(_ f: OSType) -> Bool { tenBitOrMore.contains(f) }

    static func fourCC(_ f: OSType) -> String {
        let bytes = [UInt8((f >> 24) & 0xFF), UInt8((f >> 16) & 0xFF), UInt8((f >> 8) & 0xFF), UInt8(f & 0xFF)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let s = String(bytes: bytes, encoding: .ascii) { return s }
        return String(f)
    }
}

// MARK: - Pools

/// IOSurface-backed pixel buffer pool of one format and size. Starts from a VT frame processor's
/// `sourcePixelBufferAttributes` / `destinationPixelBufferAttributes` when given, so buffers satisfy
/// the processor's alignment / extended-pixel / cache-mode requirements.
final class EnhancePool: @unchecked Sendable {
    let pool: CVPixelBufferPool
    let format: OSType
    let width: Int
    let height: Int

    init(processorAttributes: [String: any Sendable]? = nil, format: OSType, width: Int, height: Int) throws {
        var attrs: [String: Any] = [:]
        if let processorAttributes { for (k, v) in processorAttributes { attrs[k] = v } }
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        if attrs[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        if processorAttributes == nil { attrs[kCVPixelBufferMetalCompatibilityKey as String] = true }
        var p: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        guard status == kCVReturnSuccess, let p else {
            throw EnhanceError.allocationFailed("\(width)×\(height) \(EnhanceFormats.fourCC(format)) pool (\(status))")
        }
        pool = p
        self.format = format
        self.width = width
        self.height = height
    }

    func make() throws -> CVPixelBuffer {
        var b: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
        guard status == kCVReturnSuccess, let b else {
            throw EnhanceError.allocationFailed("\(width)×\(height) \(EnhanceFormats.fourCC(format)) buffer (\(status))")
        }
        return b
    }
}

/// Caches one output pool per (format, size) so callers get their own pixel format back.
final class EnhancePoolCache: @unchecked Sendable {
    private var pools: [String: EnhancePool] = [:]

    func pool(format: OSType, width: Int, height: Int) throws -> EnhancePool {
        let key = "\(format)-\(width)x\(height)"
        if let p = pools[key] { return p }
        let p = try EnhancePool(format: format, width: width, height: height)
        pools[key] = p
        return p
    }
}

// MARK: - Colour attachments

enum EnhanceAttachments {
    /// Colour attachments that stay valid when a frame is resized (unlike clean aperture / PAR).
    static var colorKeys: [CFString] { [
        kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferGammaLevelKey, kCVImageBufferICCProfileKey, kCVImageBufferChromaLocationTopFieldKey,
        kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferMasteringDisplayColorVolumeKey,
        kCVImageBufferContentLightLevelInfoKey, kCVImageBufferAmbientViewingEnvironmentKey,
    ] }

    static func copyColor(from src: CVBuffer, to dst: CVBuffer) {
        for key in colorKeys {
            if let v = CVBufferCopyAttachment(src, key, nil) {
                CVBufferSetAttachment(dst, key, v, .shouldPropagate)
            } else {
                CVBufferRemoveAttachment(dst, key)
            }
        }
    }

    static func string(_ b: CVBuffer, _ key: CFString) -> CFString? {
        guard let v = CVBufferCopyAttachment(b, key, nil), CFGetTypeID(v) == CFStringGetTypeID() else { return nil }
        return unsafeDowncast(v, to: CFString.self)
    }
}

// MARK: - Pixel transfer

/// `VTPixelTransferSession` wrapper converting between the caller's format and a processor's format.
/// Colour attachments of the original frame are carried over, and the destination YCbCr matrix /
/// primaries / transfer function are pinned to the original's so a YUV → RGB → YUV round trip uses the
/// same matrix both ways and never gamut-maps.
final class EnhanceConverter: @unchecked Sendable {
    private let session: VTPixelTransferSession
    private var currentDest: [CFString: CFString?] = [:]

    init() throws {
        var s: VTPixelTransferSession?
        let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s)
        guard status == noErr, let s else { throw EnhanceError.unsupported("VTPixelTransferSession (\(status))") }
        session = s
        VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
    }

    deinit { VTPixelTransferSessionInvalidate(session) }

    /// Transfers `src` into `dst` (any formats, same or different size). `colorReference` supplies the
    /// colour tags for `dst` (defaults to `src`).
    func transfer(_ src: CVPixelBuffer, to dst: CVPixelBuffer, colorReference: CVPixelBuffer? = nil) throws {
        let ref = colorReference ?? src
        EnhanceAttachments.copyColor(from: ref, to: dst)
        pin(kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, EnhanceAttachments.string(ref, kCVImageBufferYCbCrMatrixKey))
        pin(kVTPixelTransferPropertyKey_DestinationColorPrimaries, EnhanceAttachments.string(ref, kCVImageBufferColorPrimariesKey))
        pin(kVTPixelTransferPropertyKey_DestinationTransferFunction, EnhanceAttachments.string(ref, kCVImageBufferTransferFunctionKey))
        let status = VTPixelTransferSessionTransferImage(session, from: src, to: dst)
        guard status == noErr else {
            throw EnhanceError.processingFailed("pixel transfer \(EnhanceFormats.fourCC(CVPixelBufferGetPixelFormatType(src)))"
                + " → \(EnhanceFormats.fourCC(CVPixelBufferGetPixelFormatType(dst))) (\(status))")
        }
    }

    func convert(_ src: CVPixelBuffer, using pool: EnhancePool, colorReference: CVPixelBuffer? = nil) throws -> CVPixelBuffer {
        let dst = try pool.make()
        try transfer(src, to: dst, colorReference: colorReference)
        return dst
    }

    private func pin(_ key: CFString, _ value: CFString?) {
        if let existing = currentDest[key], existing == value { return }
        VTSessionSetProperty(session, key: key, value: value)
        currentDest.updateValue(value, forKey: key)
    }
}

// MARK: - Synchronous frame processing

private final class ProcessResultBox: @unchecked Sendable {
    var error: (any Error)?
}

extension VTFrameProcessor {
    /// Runs one processing request and waits for it (the synchronous ObjC variant isn't available in Swift).
    /// Call from a worker thread / non-async context only.
    func processAndWait(_ parameters: any VTFrameProcessorParameters, what: String) throws {
        let box = ProcessResultBox()
        let done = DispatchSemaphore(value: 0)
        process(parameters: parameters) { _, error in
            box.error = error
            done.signal()
        }
        done.wait()
        if let e = box.error { throw EnhanceError.processingFailed("\(what): \(e.localizedDescription)") }
    }
}

func makeFrame(_ buffer: CVPixelBuffer, _ time: CMTime) throws -> VTFrameProcessorFrame {
    guard let f = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time) else {
        throw EnhanceError.invalidInput("frame isn't IOSurface-backed")
    }
    return f
}

// MARK: - Plane copies (8-bit 4:2:0 bi-planar)

enum EnhancePlanes {
    /// Copies a rectangle between two 8-bit 4:2:0 bi-planar buffers (`420v`/`420f`). Coordinates and sizes
    /// must be even.
    static func copy420(from src: CVPixelBuffer, x sx: Int, y sy: Int, to dst: CVPixelBuffer, x dx: Int, y dy: Int,
                        width w: Int, height h: Int) {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        for plane in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                  let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { continue }
            let sbpr = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let dbpr = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
            // Luma: 1 byte per pixel. Chroma: half height, CbCr pairs → same byte width as luma.
            let div = plane == 0 ? 1 : 2
            let rows = h / div
            for r in 0..<rows {
                let sp = s + (sy / div + r) * sbpr + sx
                let dp = d + (dy / div + r) * dbpr + dx
                memcpy(dp, sp, w)
            }
        }
    }
}
