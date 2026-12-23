import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

struct VideoEncoderConfig: Sendable {
    var codec: VideoCodec
    var width: Int
    var height: Int
    var pixelFormat: OSType
    var encoderID: String
    var requireHardware: Bool
    var rate: RateControl
    var profile: VideoProfile
    var tenBit: Bool
    var chroma422: Bool
    var entropy: EntropyMode
    var keyframeInterval: Double
    var expectedFPS: Double
    var allowFrameReordering: Bool
    var allIntra: Bool
    var prioritizeSpeed: Bool
    var powerEfficient: Bool
    var colorPrimaries: String?
    var transferFunction: String?
    var yCbCrMatrix: String?
    var masteringDisplay: Data?
    var contentLightLevel: Data?
    var preserveDynamicHDR: Bool
    var maxFrameDelay: Int
    var expectedDuration: Double
}

/// Wraps a `VTCompressionSession` with a bounded, thread-safe output FIFO.
final class VideoEncoder: @unchecked Sendable {
    let session: VTCompressionSession
    let config: VideoEncoderConfig
    private(set) var usingHardware: Bool = false
    private(set) var effectiveEncoderID: String
    private let cond = NSCondition()
    private var outputs: [CMSampleBuffer] = []
    private var submitted = 0
    private var emitted = 0
    private var failure: OSStatus?
    private let maxPending: Int
    private let log = Logger(subsystem: "com.transcode.core", category: "encoder")

    init(config: VideoEncoderConfig) throws {
        self.config = config
        effectiveEncoderID = config.encoderID
        maxPending = max(4, config.maxFrameDelay + 3)

        var spec: [CFString: Any] = [kVTVideoEncoderSpecification_EncoderID: config.encoderID]
        if config.requireHardware {
            spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: config.pixelFormat,
            kCVPixelBufferWidthKey: config.width,
            kCVPixelBufferHeightKey: config.height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(config.width), height: Int32(config.height),
            codecType: config.codec.codecType, encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else {
            if config.requireHardware {
                throw TranscodeError.encoderRefusedConfiguration(
                    codec: config.codec.displayName, detail: "\(config.width)×\(config.height), status \(status)")
            }
            throw TranscodeError.hardwareEncoderUnavailable(codec: config.codec.displayName)
        }
        session = s
        try configure()
        let prep = VTCompressionSessionPrepareToEncodeFrames(session)
        if prep != noErr {
            VTCompressionSessionInvalidate(session)
            throw TranscodeError.encoderRefusedConfiguration(codec: config.codec.displayName, detail: "prepare status \(prep)")
        }
        if let b = VideoEncoder.copyProperty(session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder) as? Bool {
            usingHardware = b
        } else {
            usingHardware = config.requireHardware
        }
        if let id = VideoEncoder.copyProperty(session, kVTCompressionPropertyKey_EncoderID) as? String {
            effectiveEncoderID = id
        }
        log.info("Encoder \(self.effectiveEncoderID, privacy: .public) hw=\(self.usingHardware) \(config.width)x\(config.height)")
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    static func copyProperty(_ session: VTSession, _ key: CFString) -> CFTypeRef? {
        var value: Unmanaged<CFTypeRef>?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: UnsafeMutableRawPointer($0))
        }
        guard status == noErr else { return nil }
        return value?.takeRetainedValue()
    }

    private var supportedKeys: Set<String> = []

    @discardableResult
    private func set(_ key: CFString, _ value: CFTypeRef?, required: Bool = false) throws -> Bool {
        guard supportedKeys.isEmpty || supportedKeys.contains(key as String) else {
            if required {
                throw TranscodeError.encoderRefusedConfiguration(codec: config.codec.displayName, detail: "\(key) unsupported")
            }
            return false
        }
        let st = VTSessionSetProperty(session, key: key, value: value)
        if st != noErr {
            log.notice("VT property \(key as String, privacy: .public) rejected: \(st)")
            if required {
                throw TranscodeError.encoderRefusedConfiguration(codec: config.codec.displayName, detail: "\(key) → \(st)")
            }
            return false
        }
        return true
    }

    private func configure() throws {
        var dict: CFDictionary?
        if VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &dict) == noErr,
           let d = dict as? [String: Any] {
            supportedKeys = Set(d.keys)
        }
        let c = config
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, c.expectedFPS as CFNumber)
        if c.expectedDuration > 0 { try set(kVTCompressionPropertyKey_ExpectedDuration, c.expectedDuration as CFNumber) }
        try set(kVTCompressionPropertyKey_MaximizePowerEfficiency, c.powerEfficient ? kCFBooleanTrue : kCFBooleanFalse)
        if c.prioritizeSpeed { try set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue) }

        if let pl = profileLevel() { try set(kVTCompressionPropertyKey_ProfileLevel, pl, required: true) }

        if c.codec.supportsBitrateControl || c.codec == .jpeg {
            switch c.rate.mode {
            case .quality:
                try set(kVTCompressionPropertyKey_Quality, Float(min(1, max(0, c.rate.quality))) as CFNumber)
            case .averageBitrate:
                try set(kVTCompressionPropertyKey_AverageBitRate, (c.rate.bitrateKbps * 1000) as CFNumber, required: true)
                if c.rate.peakMultiplier > 0 {
                    let bytesPerSecond = Double(c.rate.bitrateKbps) * 1000 / 8 * c.rate.peakMultiplier
                    try set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecond as CFNumber, 1.0 as CFNumber] as CFArray)
                }
            case .constantBitrate:
                if !(try set(kVTCompressionPropertyKey_ConstantBitRate, (c.rate.bitrateKbps * 1000) as CFNumber)) {
                    try set(kVTCompressionPropertyKey_AverageBitRate, (c.rate.bitrateKbps * 1000) as CFNumber, required: true)
                }
            }
        }

        if c.codec.supportsBitrateControl {
            if c.allIntra {
                try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1 as CFNumber)
                try set(kVTCompressionPropertyKey_AllowTemporalCompression, kCFBooleanFalse)
                try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
            } else {
                if c.keyframeInterval > 0 {
                    try set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, c.keyframeInterval as CFNumber)
                    try set(kVTCompressionPropertyKey_MaxKeyFrameInterval,
                            max(1, Int((c.keyframeInterval * c.expectedFPS).rounded())) as CFNumber)
                }
                try set(kVTCompressionPropertyKey_AllowFrameReordering, c.allowFrameReordering ? kCFBooleanTrue : kCFBooleanFalse)
            }
            if c.maxFrameDelay > 0 { try set(kVTCompressionPropertyKey_MaxFrameDelayCount, c.maxFrameDelay as CFNumber) }
            if c.codec == .h264 {
                let baseline = c.profile == .h264Baseline
                switch c.entropy {
                case .cavlc: try set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CAVLC)
                case .cabac where !baseline: try set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
                default: break
                }
            }
        }

        if let p = c.colorPrimaries { try set(kVTCompressionPropertyKey_ColorPrimaries, p as CFString) }
        if let t = c.transferFunction { try set(kVTCompressionPropertyKey_TransferFunction, t as CFString) }
        if let m = c.yCbCrMatrix { try set(kVTCompressionPropertyKey_YCbCrMatrix, m as CFString) }
        if let md = c.masteringDisplay { try set(kVTCompressionPropertyKey_MasteringDisplayColorVolume, md as CFData) }
        if let cl = c.contentLightLevel { try set(kVTCompressionPropertyKey_ContentLightLevelInfo, cl as CFData) }
        if c.transferFunction == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            || c.transferFunction == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
            try set(kVTCompressionPropertyKey_HDRMetadataInsertionMode, kVTHDRMetadataInsertionMode_Auto)
            if c.preserveDynamicHDR { try set(kVTCompressionPropertyKey_PreserveDynamicHDRMetadata, kCFBooleanTrue) }
        }
    }

    private func profileLevel() -> CFString? {
        switch config.codec {
        case .h264:
            switch config.profile {
            case .h264Baseline: return kVTProfileLevel_H264_Baseline_AutoLevel
            case .h264Main: return kVTProfileLevel_H264_Main_AutoLevel
            default: return kVTProfileLevel_H264_High_AutoLevel
            }
        case .hevc:
            if config.chroma422 || config.profile == .hevcMain42210 { return kVTProfileLevel_HEVC_Main42210_AutoLevel }
            if config.tenBit || config.profile == .hevcMain10 { return kVTProfileLevel_HEVC_Main10_AutoLevel }
            return kVTProfileLevel_HEVC_Main_AutoLevel
        default:
            return nil
        }
    }

    /// The encoder's preferred input pool (matches pixel format and size; zero-copy).
    var pixelBufferPool: CVPixelBufferPool? { VTCompressionSessionGetPixelBufferPool(session) }

    func setPowerEfficient(_ on: Bool) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: on ? kCFBooleanTrue : kCFBooleanFalse)
    }

    /// Submits a frame. Blocks while too many frames are pending inside the encoder.
    func encode(_ buffer: CVPixelBuffer, pts: CMTime, duration: CMTime, forceKeyframe: Bool) throws {
        cond.lock()
        var waited = 0
        while submitted - emitted >= maxPending && failure == nil {
            if !cond.wait(until: Date(timeIntervalSinceNow: 1)) {
                waited += 1
                // Encoders with deeper lookahead than MaxFrameDelayCount: let one more in rather than deadlock.
                if waited >= 2 { break }
            }
        }
        if let f = failure { cond.unlock(); throw encodeError(f) }
        submitted += 1
        cond.unlock()

        let props: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: pts, duration: duration,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, flags, sample in
            self?.handleOutput(status: status, flags: flags, sample: sample)
        }
        if status != noErr {
            cond.lock(); submitted -= 1; cond.unlock()
            throw encodeError(status)
        }
    }

    private func handleOutput(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?) {
        cond.lock()
        emitted += 1
        if status != noErr {
            failure = status
        } else if let sample, !flags.contains(.frameDropped) {
            outputs.append(sample)
        }
        cond.broadcast()
        cond.unlock()
    }

    private func encodeError(_ status: OSStatus) -> TranscodeError {
        .encoderRefusedConfiguration(codec: config.codec.displayName, detail: "encode status \(status)")
    }

    /// Non-blocking pop of the next encoded sample.
    func nextOutput() throws -> CMSampleBuffer? {
        cond.lock(); defer { cond.unlock() }
        if let f = failure { throw encodeError(f) }
        return outputs.isEmpty ? nil : outputs.removeFirst()
    }

    func peekOutput() throws -> CMSampleBuffer? {
        cond.lock(); defer { cond.unlock() }
        if let f = failure { throw encodeError(f) }
        return outputs.first
    }

    var hasOutput: Bool {
        cond.lock(); defer { cond.unlock() }
        return !outputs.isEmpty
    }

    /// Blocks until an output is available, or nothing is pending.
    func waitForOutput(timeout: TimeInterval = 0.25) {
        cond.lock()
        if outputs.isEmpty && submitted > emitted && failure == nil {
            _ = cond.wait(until: Date(timeIntervalSinceNow: timeout))
        }
        cond.unlock()
    }

    /// Flushes all pending frames (blocks until emitted).
    func finish() throws {
        let st = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        if st != noErr { throw encodeError(st) }
    }
}

enum PixelFormats {
    static let yuv420_8 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    static let yuv420_10 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    static let yuv422_10 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    static let yuv444_10 = kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
    static let ayuv4444_16 = kCVPixelFormatType_4444AYpCbCr16
    static let bgra = kCVPixelFormatType_32BGRA

    static func encoderInput(codec: VideoCodec, tenBit: Bool, chroma422: Bool, alpha: Bool) -> OSType {
        switch codec {
        case .prores4444, .prores4444XQ: return alpha ? ayuv4444_16 : yuv444_10
        case .prores422Proxy, .prores422LT, .prores422, .prores422HQ: return yuv422_10
        case .jpeg: return yuv420_8
        case .hevc where chroma422: return yuv422_10
        default: return tenBit ? yuv420_10 : yuv420_8
        }
    }

    static func is10Bit(_ f: OSType) -> Bool { f != yuv420_8 && f != bgra }
}
