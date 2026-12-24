import Foundation

/// A track in a container macOS can't read, described in container-neutral terms.
struct ForeignTrack: Sendable {
    enum Kind: Sendable { case video, audio, subtitle, other }

    struct Colour: Sendable {
        var matrix: Int?
        var primaries: Int?
        var transfer: Int?
        /// 1 = broadcast (limited), 2 = full.
        var range: Int?
        var bitsPerChannel: Int?
        var maxCLL: Int?
        var maxFALL: Int?
    }

    var number: Int
    var kind: Kind
    var codecID: String
    var codecPrivate: Data?
    var name: String?
    /// ISO 639-2 code ("eng"), or nil when undetermined.
    var language: String?
    var isDefault = true
    var isEnabled = true
    var isForced = false
    /// Nanoseconds per frame (video) or per block (audio), when the container states it.
    var defaultDuration: Int64?
    /// Nanoseconds of decoder delay to trim from the start (Opus pre-skip).
    var codecDelay: Int64 = 0

    // Video
    var width = 0
    var height = 0
    var displayWidth: Int?
    var displayHeight: Int?
    var crop = (top: 0, bottom: 0, left: 0, right: 0)
    var colour: Colour?
    var interlaced = false

    // Audio
    var sampleRate: Double = 0
    var outputSampleRate: Double?
    var channels = 0
    var bitDepth: Int?

    // Content encoding (Matroska): header stripping, zlib, encryption.
    var strippedHeader: Data?
    var zlibCompressed = false
    var unsupportedEncoding = false
}

/// One block of compressed data. `frames` holds more than one entry when the container laced them together.
struct ForeignPacket {
    /// Timestamps past this (nanoseconds, about 73 years) only occur in damaged or hostile files.
    static let maxTime: Int64 = 1 << 61
    /// Longest believable packet or frame (about 73 minutes).
    static let maxDuration: Int64 = 1 << 42
    /// Longest believable stated length of a file, in seconds.
    static let maxSeconds = Double(maxTime) / 1e9

    var track: Int
    /// Presentation time in nanoseconds.
    var pts: Int64
    /// Nanoseconds, when known.
    var duration: Int64?
    var keyframe: Bool
    var frames: [Data]
    /// Nanoseconds of padding to drop from the end of this packet (Opus end trimming).
    var discardPadding: Int64? = nil
    /// The stream is gapless and `pts` is only an estimate (Ogg Vorbis): decoded audio continues where the last
    /// packet ended instead of following `pts`.
    var continuous = false
}

/// A demuxer for a container macOS has no reader for.
protocol ForeignDemuxer: AnyObject {
    var formatName: String { get }
    var tracks: [ForeignTrack] { get }
    /// Seconds, if the file states it.
    var duration: Double? { get }
    var title: String? { get }
    var chapters: [ChapterInfo] { get }
    var bytesRead: Int64 { get }
    var totalBytes: Int64 { get }
    func nextPacket() throws -> ForeignPacket?
}

enum DemuxError: Error, CustomStringConvertible {
    case notRecognized
    case malformed(String)

    var description: String {
        switch self {
        case .notRecognized: "not a recognised container"
        case .malformed(let s): "malformed file (\(s))"
        }
    }
}
