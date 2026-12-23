import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

/// Output container / file format.
public enum ContainerFormat: String, Codable, Sendable, CaseIterable, Hashable {
    case mp4, mov, m4v, m4a, caf, wav, aiff
    /// Written by Transcode's own muxers from an intermediate AVFoundation file (see `intermediate`).
    case mkv, flac, opus
    /// MPEG-4 audiobook: an M4A with chapters and a `.m4b` extension.
    case m4b
    case heic, heics, jpeg, png, tiff, gif, bmp, webp, avif, jpeg2000, pdf

    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .jpeg2000: "jp2"
        case .aiff: "aiff"
        default: rawValue
        }
    }

    public var avFileType: AVFileType? {
        switch self {
        case .mp4: .mp4
        case .mov: .mov
        case .m4v: .m4v
        case .m4a, .m4b: .m4a
        case .caf: .caf
        case .wav: .wav
        case .aiff: .aiff
        case .mkv, .flac, .opus: intermediate.avFileType
        default: nil
        }
    }

    /// Formats AVFoundation can't write: the pipeline writes this container first, then Transcode rewraps it.
    public var intermediate: ContainerFormat {
        switch self {
        case .mkv: .mov
        case .flac, .opus: .caf
        default: self
        }
    }

    public var needsRewrap: Bool { intermediate != self }

    public var utType: UTType {
        switch self {
        case .mp4: .mpeg4Movie
        case .mov: .quickTimeMovie
        case .m4v: UTType("com.apple.m4v-video") ?? .mpeg4Movie
        case .m4a: .mpeg4Audio
        case .caf: UTType("com.apple.coreaudio-format") ?? .audio
        case .wav: .wav
        case .aiff: .aiff
        case .mkv: UTType("org.matroska.mkv") ?? .movie
        case .flac: UTType("org.xiph.flac") ?? .audio
        case .opus: UTType("org.xiph.opus") ?? UTType("org.xiph.ogg-audio") ?? .audio
        case .m4b: UTType("com.apple.protected-mpeg-4-audio-b") ?? UTType(filenameExtension: "m4b") ?? .mpeg4Audio
        case .heic: .heic
        case .heics: UTType("public.heics") ?? .heic
        case .jpeg: .jpeg
        case .png: .png
        case .tiff: .tiff
        case .gif: .gif
        case .bmp: .bmp
        case .webp: .webP
        case .avif: UTType("public.avif") ?? .image
        case .jpeg2000: UTType("public.jpeg-2000") ?? .image
        case .pdf: .pdf
        }
    }

    public var isVideoContainer: Bool { [.mp4, .mov, .m4v, .mkv].contains(self) }
    public var isAudioContainer: Bool { [.m4a, .m4b, .caf, .wav, .aiff, .flac, .opus].contains(self) }
    public var isImage: Bool { !isVideoContainer && !isAudioContainer && self != .pdf }
    /// MPEG-4 family (fast-start applies, tx3g subtitles).
    public var isMPEG4Family: Bool { [.mp4, .m4v, .m4a, .m4b].contains(self) }

    public var displayName: String {
        switch self {
        case .mp4: "MP4"
        case .mov: "QuickTime (MOV)"
        case .m4v: "M4V"
        case .m4a: "M4A"
        case .caf: "Core Audio (CAF)"
        case .wav: "WAV"
        case .aiff: "AIFF"
        case .mkv: "Matroska (MKV)"
        case .flac: "FLAC"
        case .opus: "Opus"
        case .m4b: "Audiobook (M4B)"
        case .heic: "HEIC"
        case .heics: "Animated HEIC"
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .tiff: "TIFF"
        case .gif: "GIF"
        case .bmp: "BMP"
        case .webp: "WebP"
        case .avif: "AVIF"
        case .jpeg2000: "JPEG 2000"
        case .pdf: "PDF"
        }
    }
}

public enum VideoCodec: String, Codable, Sendable, CaseIterable, Hashable {
    case h264, hevc, av1
    case prores422Proxy, prores422LT, prores422, prores422HQ, prores4444, prores4444XQ
    case jpeg

    public var codecType: CMVideoCodecType {
        switch self {
        case .h264: kCMVideoCodecType_H264
        case .hevc: kCMVideoCodecType_HEVC
        case .av1: kCMVideoCodecType_AV1
        case .prores422Proxy: kCMVideoCodecType_AppleProRes422Proxy
        case .prores422LT: kCMVideoCodecType_AppleProRes422LT
        case .prores422: kCMVideoCodecType_AppleProRes422
        case .prores422HQ: kCMVideoCodecType_AppleProRes422HQ
        case .prores4444: kCMVideoCodecType_AppleProRes4444
        case .prores4444XQ: kCMVideoCodecType_AppleProRes4444XQ
        case .jpeg: kCMVideoCodecType_JPEG
        }
    }

    public var isProRes: Bool { rawValue.hasPrefix("prores") }
    /// Codecs whose rate is controlled by the encoder's intrinsic quality ladder (no bitrate control).
    public var isIntraOnlyProfessional: Bool { isProRes }
    public var supportsTenBit: Bool { self == .hevc || self == .av1 || isProRes }
    public var supportsBitrateControl: Bool { [.h264, .hevc, .av1].contains(self) }

    public var displayName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .av1: "AV1"
        case .prores422Proxy: "ProRes 422 Proxy"
        case .prores422LT: "ProRes 422 LT"
        case .prores422: "ProRes 422"
        case .prores422HQ: "ProRes 422 HQ"
        case .prores4444: "ProRes 4444"
        case .prores4444XQ: "ProRes 4444 XQ"
        case .jpeg: "Motion JPEG"
        }
    }

    public var shortName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .av1: "AV1"
        case .jpeg: "MJPEG"
        default: "ProRes"
        }
    }

    /// Approximate efficiency relative to H.264 (bits needed for equal quality).
    public var relativeEfficiency: Double {
        switch self {
        case .hevc: 0.65
        case .av1: 0.55
        default: 1
        }
    }

    public static func from(codecType: CMVideoCodecType) -> VideoCodec? {
        allCases.first { $0.codecType == codecType }
    }
}

public enum AudioCodec: String, Codable, Sendable, CaseIterable, Hashable {
    case aac, heAAC, heAACv2, alac, pcm16, pcm24, pcm32f, opus, flac

    public var formatID: AudioFormatID {
        switch self {
        case .aac: kAudioFormatMPEG4AAC
        case .heAAC: kAudioFormatMPEG4AAC_HE
        case .heAACv2: kAudioFormatMPEG4AAC_HE_V2
        case .alac: kAudioFormatAppleLossless
        case .pcm16, .pcm24, .pcm32f: kAudioFormatLinearPCM
        case .opus: kAudioFormatOpus
        case .flac: kAudioFormatFLAC
        }
    }

    public var isLossless: Bool { [.alac, .pcm16, .pcm24, .pcm32f, .flac].contains(self) }
    public var isPCM: Bool { [.pcm16, .pcm24, .pcm32f].contains(self) }
    public var usesBitrate: Bool { [.aac, .heAAC, .heAACv2, .opus].contains(self) }

    public var displayName: String {
        switch self {
        case .aac: "AAC"
        case .heAAC: "HE-AAC"
        case .heAACv2: "HE-AAC v2"
        case .alac: "Apple Lossless"
        case .pcm16: "PCM 16-bit"
        case .pcm24: "PCM 24-bit"
        case .pcm32f: "PCM 32-bit float"
        case .opus: "Opus"
        case .flac: "FLAC"
        }
    }
}

extension CMVideoCodecType {
    public var fourCCString: String {
        let bytes = [24, 16, 8, 0].map { UInt8((self >> UInt32($0)) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(self)"
    }
}

public func fourCC(_ value: FourCharCode) -> String { value.fourCCString }
