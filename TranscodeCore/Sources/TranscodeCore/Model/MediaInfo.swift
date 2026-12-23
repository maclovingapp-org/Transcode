import CoreGraphics
import Foundation

public enum MediaKind: String, Codable, Sendable, Hashable {
    case video, audio, image, unsupported
}

public enum HDRFormat: String, Codable, Sendable, Hashable {
    case sdr, hdr10, hlg, dolbyVision

    public var isHDR: Bool { self != .sdr }

    public var displayName: String {
        switch self {
        case .sdr: "SDR"
        case .hdr10: "HDR10"
        case .hlg: "HLG"
        case .dolbyVision: "Dolby Vision"
        }
    }
}

public struct VideoTrackInfo: Codable, Sendable, Hashable {
    public var trackID: Int32
    public var codecFourCC: String
    public var codec: VideoCodec?
    /// Encoded (storage) size.
    public var encodedWidth: Int
    public var encodedHeight: Int
    /// Size after applying preferredTransform and pixel aspect ratio.
    public var displayWidth: Int
    public var displayHeight: Int
    /// Clockwise rotation implied by preferredTransform (0/90/180/270).
    public var rotation: Int
    public var isMirrored: Bool
    public var transform: [Double]
    public var nominalFrameRate: Double
    public var minFrameDuration: Double
    public var isVariableFrameRate: Bool
    public var estimatedBitrate: Double
    public var bitDepth: Int
    public var hdr: HDRFormat
    public var colorPrimaries: String?
    public var transferFunction: String?
    public var yCbCrMatrix: String?
    public var pixelAspectRatio: Double
    public var isInterlaced: Bool
    public var hasAlpha: Bool
    public var isSpatial: Bool

    public var affineTransform: CGAffineTransform {
        guard transform.count == 6 else { return .identity }
        return CGAffineTransform(a: transform[0], b: transform[1], c: transform[2], d: transform[3], tx: transform[4], ty: transform[5])
    }
}

public struct AudioTrackInfo: Codable, Sendable, Hashable {
    public var trackID: Int32
    public var formatFourCC: String
    public var codecName: String
    public var channels: Int
    public var sampleRate: Double
    public var estimatedBitrate: Double
    public var languageCode: String?
    public var isEnabled: Bool
}

public struct SubtitleTrackInfo: Codable, Sendable, Hashable {
    public var trackID: Int32
    public var formatFourCC: String
    public var languageCode: String?
    public var displayName: String
    /// File URL for sidecar .srt/.vtt tracks; nil for embedded tracks.
    public var sidecarURL: URL?
}

public struct ChapterInfo: Codable, Sendable, Hashable {
    public var title: String
    public var start: Double
    public var duration: Double

    public init(title: String, start: Double, duration: Double) {
        self.title = title
        self.start = start
        self.duration = duration
    }
}

public struct ImageInfo: Codable, Sendable, Hashable {
    public var typeIdentifier: String
    public var width: Int
    public var height: Int
    public var frameCount: Int
    public var hasAlpha: Bool
    public var orientation: Int
    public var hasDepth: Bool
}

public struct MediaInfo: Codable, Sendable, Hashable {
    public var url: URL
    public var kind: MediaKind
    public var fileSize: Int64
    public var containerType: String
    public var duration: Double
    public var video: [VideoTrackInfo]
    public var audio: [AudioTrackInfo]
    public var subtitles: [SubtitleTrackInfo]
    public var chapters: [ChapterInfo]
    public var image: ImageInfo?
    public var metadataItemCount: Int
    public var hasTimecode: Bool
    /// Why the file cannot be used, when `kind == .unsupported`.
    public var unsupportedReason: UnsupportedReason?
    /// Set for containers Transcode reads itself (e.g. "Matroska", "WebM").
    public var sourceFormat: String?
    /// Plain-language notes about tracks that couldn't be carried over.
    public var notes: [String]?

    public var primaryVideo: VideoTrackInfo? { video.first }

    public var displaySize: CGSize? {
        if let v = primaryVideo { return CGSize(width: v.displayWidth, height: v.displayHeight) }
        if let i = image { return CGSize(width: i.width, height: i.height) }
        return nil
    }

    public static func placeholder(url: URL, kind: MediaKind) -> MediaInfo {
        MediaInfo(url: url, kind: kind, fileSize: 0, containerType: url.pathExtension.lowercased(), duration: 0,
                  video: [], audio: [], subtitles: [], chapters: [], image: nil,
                  metadataItemCount: 0, hasTimecode: false, unsupportedReason: nil)
    }
}

public struct UnsupportedReason: Codable, Sendable, Hashable, Error {
    public enum Code: String, Codable, Sendable {
        case unsupportedContainer
        case undecodableCodec
        case noMediaTracks
        case protectedContent
        case unreadable
    }
    public var code: Code
    /// Container or codec we believe the file uses (e.g. "MKV", "VP9").
    public var detail: String

    public init(code: Code, detail: String) {
        self.code = code
        self.detail = detail
    }

    /// Warm, specific, actionable copy for the unsupported-file state.
    public var message: String {
        switch code {
        case .unsupportedContainer:
            "This file is \(detail), a format macOS can't open. Transcode only uses Apple's built-in engines, so it can't read it. A tool like ffmpeg can remux it to MP4 first."
        case .undecodableCodec:
            "This file uses a codec macOS can't decode (\(detail)). Transcode only uses Apple's built-in engines, so it can't open it. A tool like ffmpeg can convert it to H.264 or HEVC first."
        case .noMediaTracks:
            "This file doesn't contain any audio, video or image data Transcode can use."
        case .protectedContent:
            "This file is copy-protected, so it can't be converted."
        case .unreadable:
            "macOS couldn't read this file (\(detail)). It may be damaged or still downloading."
        }
    }
}
