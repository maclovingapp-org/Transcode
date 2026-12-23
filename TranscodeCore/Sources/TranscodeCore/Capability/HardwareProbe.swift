import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import VideoToolbox

public struct EncoderInfo: Codable, Sendable, Hashable {
    public var codec: VideoCodec
    public var hardwareEncoderID: String?
    public var softwareEncoderID: String?
    public var supportsTenBit: Bool
    public var supports422: Bool
    public var supportsConstantBitRate: Bool

    public var hasHardware: Bool { hardwareEncoderID != nil }
}

/// Everything Transcode learned about this Mac at launch.
public struct Capabilities: Codable, Sendable, Hashable {
    public var probeVersion: Int = Capabilities.currentVersion
    public var osVersion: String
    public var chipName: String
    public var memoryGB: Int
    public var mediaEngineCount: Int
    public var encoders: [VideoCodec: EncoderInfo]
    public var hardwareDecode: [String: Bool]
    public var imageWriteTypes: [String]
    public var imageReadTypes: [String]
    /// container rawValue → audio codecs the writer accepts.
    public var audioWriters: [String: [AudioCodec]]
    /// Apple machine-learning video processing available on this Mac.
    public var superResolutionScales: [Int] = []
    public var frameInterpolation = false
    public var temporalNoiseFilter = false
    /// Apple Sound Isolation audio unit.
    public var voiceIsolation = false

    public static let currentVersion = 5

    public func encoder(_ codec: VideoCodec) -> EncoderInfo? { encoders[codec] }

    public func canEncode(_ codec: VideoCodec, allowSoftware: Bool) -> Bool {
        guard let e = encoders[codec] else { return false }
        return e.hasHardware || (allowSoftware && e.softwareEncoderID != nil)
    }

    public func canWriteImage(_ format: ContainerFormat) -> Bool {
        imageWriteTypes.contains(format.utType.identifier)
    }

    public func canWriteAudio(_ codec: AudioCodec, in container: ContainerFormat) -> Bool {
        switch container {
        case .flac: codec == .flac && (audioWriters[ContainerFormat.caf.rawValue]?.contains(.flac) ?? false)
        case .opus: codec == .opus && (audioWriters[ContainerFormat.caf.rawValue]?.contains(.opus) ?? false)
        case .m4b: audioWriters[ContainerFormat.m4a.rawValue]?.contains(codec) ?? false
        case .mkv: audioWriters[ContainerFormat.mov.rawValue]?.contains(codec) ?? false
        default: audioWriters[container.rawValue]?.contains(codec) ?? false
        }
    }

    public var isLowMemory: Bool { memoryGB <= 8 }

    /// Default concurrent video jobs: one per Media Engine, min 1, max 4.
    public var recommendedVideoConcurrency: Int { min(4, max(1, mediaEngineCount)) }

    /// Frames allowed in flight between reader and encoder output.
    public var framesInFlight: Int { isLowMemory ? 3 : 4 }

    public func supports(_ requirement: Preset.Requirement) -> Bool {
        switch requirement {
        case .hardwareAV1Encoder: encoders[.av1]?.hasHardware ?? false
        case .hevc422Encoder: encoders[.hevc]?.supports422 ?? false
        case .opusInCAF: canWriteAudio(.opus, in: .caf)
        case .flacInCAF: canWriteAudio(.flac, in: .caf)
        }
    }

    public func supports(_ preset: Preset) -> Bool {
        guard preset.requirements.allSatisfy(supports) else { return false }
        let s = preset.settings
        switch s.kind {
        case .video:
            if s.video.mode == .encode, !canEncode(s.video.codec, allowSoftware: true) { return false }
            if s.audio.mode == .encode, !canWriteAudio(s.audio.codec, in: s.container) { return false }
        case .audio:
            if s.audio.mode == .encode, !canWriteAudio(s.audio.codec, in: s.container) { return false }
        case .image, .frame, .imageSequence:
            if !canWriteImage(s.image.format) { return false }
        case .animation:
            if !canWriteImage(s.animation.format) { return false }
        case .contactSheet:
            if !canWriteImage(s.contactSheet.format) { return false }
        case .pdf:
            break
        }
        return true
    }
}

public enum HardwareProbe {
    /// Runs the full probe. Takes ~50–150 ms; call off the main actor.
    public static func probe() -> Capabilities {
        let encoders = probeEncoders()
        ForeignCodecs.registerSupplementalDecoders() // VP9 (WebM/MKV) decoding is opt-in per process
        let decode: [String: Bool] = [
            "H.264": VTIsHardwareDecodeSupported(kCMVideoCodecType_H264),
            "HEVC": VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
            "AV1": VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1),
            "ProRes": VTIsHardwareDecodeSupported(kCMVideoCodecType_AppleProRes422),
            "VP9": VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9),
        ]
        let chip = sysctlString("machdep.cpu.brand_string") ?? "Apple silicon"
        let memBytes = ProcessInfo.processInfo.physicalMemory
        let writeTypes = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        let readTypes = (CGImageSourceCopyTypeIdentifiers() as? [String]) ?? []
        return Capabilities(
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            chipName: chip,
            memoryGB: Int((Double(memBytes) / 1_073_741_824).rounded()),
            mediaEngineCount: estimateMediaEngines(chip: chip),
            encoders: encoders,
            hardwareDecode: decode,
            imageWriteTypes: writeTypes,
            imageReadTypes: readTypes,
            audioWriters: probeAudioWriters(),
            superResolutionScales: SuperResolutionUpscaler.supportedScales.filter { SuperResolutionUpscaler.isSupported(scale: $0) },
            frameInterpolation: FrameInterpolator.isSupported,
            temporalNoiseFilter: TemporalDenoiser.isSupported,
            voiceIsolation: VoiceIsolator.isAvailable
        )
    }

    /// Media Engine (video encode engine) count from the chip name.
    /// Base/Pro parts have one encode engine, Max two, Ultra four.
    public static func estimateMediaEngines(chip: String) -> Int {
        let c = chip.lowercased()
        if c.contains("ultra") { return 4 }
        if c.contains("max") { return 2 }
        return 1
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func probeEncoders() -> [VideoCodec: EncoderInfo] {
        var listRef: CFArray?
        guard VTCopyVideoEncoderList(nil, &listRef) == noErr, let list = listRef as? [[String: Any]] else { return [:] }
        var result: [VideoCodec: EncoderInfo] = [:]
        for entry in list {
            guard let typeNum = entry[kVTVideoEncoderList_CodecType as String] as? NSNumber,
                  let codec = VideoCodec.from(codecType: typeNum.uint32Value),
                  let id = entry[kVTVideoEncoderList_EncoderID as String] as? String
            else { continue }
            // Skip muxed-alpha / depth wrapper encoders that share a codec type.
            if id.contains(":") { continue }
            let hw = (entry[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) ?? false
            var info = result[codec] ?? EncoderInfo(codec: codec, hardwareEncoderID: nil, softwareEncoderID: nil,
                                                    supportsTenBit: false, supports422: false, supportsConstantBitRate: false)
            if hw { info.hardwareEncoderID = id } else if info.softwareEncoderID == nil { info.softwareEncoderID = id }
            result[codec] = info
        }
        for (codec, var info) in result {
            if codec.isProRes {
                info.supportsTenBit = true
                info.supports422 = true
            } else if codec == .hevc || codec == .h264 || codec == .av1, let hwID = info.hardwareEncoderID {
                let probe = probeSession(codec: codec, encoderID: hwID)
                info.supportsTenBit = codec != .h264 && probe.tenBit
                info.supports422 = probe.fourTwoTwo
                info.supportsConstantBitRate = probe.cbr
            }
            result[codec] = info
        }
        return result
    }

    private struct SessionProbe { var tenBit = false; var fourTwoTwo = false; var cbr = false }

    private static func probeSession(codec: VideoCodec, encoderID: String) -> SessionProbe {
        var out = SessionProbe()
        var session: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EncoderID: encoderID,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 1280, height: 720, codecType: codec.codecType,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { return out }
        defer { VTCompressionSessionInvalidate(session) }
        var supported: CFDictionary?
        if VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supported) == noErr,
           let dict = supported as? [String: Any] {
            out.cbr = dict[kVTCompressionPropertyKey_ConstantBitRate as String] != nil
            if codec == .hevc,
               let pl = dict[kVTCompressionPropertyKey_ProfileLevel as String] as? [String: Any],
               let values = pl[kVTPropertySupportedValueListKey as String] as? [String] {
                out.tenBit = values.contains(kVTProfileLevel_HEVC_Main10_AutoLevel as String)
                out.fourTwoTwo = values.contains(kVTProfileLevel_HEVC_Main42210_AutoLevel as String)
            } else if codec == .av1 {
                out.tenBit = true
            }
        }
        return out
    }

    static func probeAudioWriters() -> [String: [AudioCodec]] {
        let tmp = FileManager.default.temporaryDirectory
        var result: [String: [AudioCodec]] = [:]
        let containers: [ContainerFormat] = [.mp4, .mov, .m4v, .m4a, .caf, .wav, .aiff]
        for container in containers {
            guard let type = container.avFileType else { continue }
            let url = tmp.appendingPathComponent("transcode-probe-\(UUID().uuidString).\(container.fileExtension)")
            guard let writer = try? AVAssetWriter(outputURL: url, fileType: type) else { continue }
            var ok: [AudioCodec] = []
            for codec in AudioCodec.allCases {
                let settings = AudioPipeline.outputSettings(codec: codec, channels: 2, sampleRate: 48_000,
                                                            bitrateKbps: 128, container: container)
                if writer.canApply(outputSettings: settings, forMediaType: .audio) { ok.append(codec) }
            }
            result[container.rawValue] = ok
            try? FileManager.default.removeItem(at: url)
        }
        return result
    }
}

/// Caches the probe on disk so launches stay fast; re-probed on OS change or wake.
public enum CapabilityCache {
    public static func load(from url: URL) -> Capabilities? {
        guard let data = try? Data(contentsOf: url),
              let caps = try? JSONDecoder().decode(Capabilities.self, from: data),
              caps.probeVersion == Capabilities.currentVersion,
              caps.osVersion == ProcessInfo.processInfo.operatingSystemVersionString
        else { return nil }
        return caps
    }

    public static func save(_ caps: Capabilities, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(caps) { try? data.write(to: url, options: .atomic) }
    }
}
