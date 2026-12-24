import Foundation

/// Flash Video demuxer (FLV), including Enhanced RTMP/FLV (HEVC, AV1, VP9, Opus, AC-3 via FourCC headers).
///
/// Tags are read in file order. The first few hundred are scanned up front for codec configuration (AVC/HEVC
/// sequence headers, AAC AudioSpecificConfig) and `onMetaData`, then streaming restarts from the first tag.
final class FLVDemuxer: ForeignDemuxer {
    let formatName = "Flash Video"
    private(set) var tracks: [ForeignTrack] = []
    private(set) var duration: Double?
    private(set) var title: String?
    let chapters: [ChapterInfo] = []
    var bytesRead: Int64 { src.position }
    var totalBytes: Int64 { src.size }

    static let videoTrack = 1
    static let audioTrack = 2

    private let src: ByteSource
    private var firstTag: Int64 = 0
    private var videoKind: VideoKind?
    private var audioKind: AudioKind?

    private enum VideoKind: Equatable { case legacyAVC, legacyHEVC, enhanced(String), unsupported }
    private enum AudioKind: Equatable { case aac, mp3, pcm, alaw, ulaw, enhanced(String), unsupported }

    static func sniff(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4), d.count == 4 else { return false }
        return d.elementsEqual([0x46, 0x4C, 0x56, 0x01]) // "FLV" v1
    }

    init(url: URL) throws {
        src = try ByteSource(url: url)
        let header = try src.read(9)
        guard header.starts(with: [0x46, 0x4C, 0x56]) else { throw DemuxError.notRecognized }
        var c = ByteCursor(header)
        _ = c.bytes(5)
        let offset = Int64(c.uint(4) ?? 9)
        src.seek(to: offset + 4) // skip PreviousTagSize0
        firstTag = src.position

        var video: ForeignTrack?
        var audio: ForeignTrack?
        var videoTimes: [Int64] = []
        var frameRate: Double?
        var meta: (width: Int, height: Int) = (0, 0)
        var lastTimestamp: Int64 = 0
        var scanned = 0
        while scanned < 800, let tag = try? readTag() {
            scanned += 1
            lastTimestamp = tag.timestamp
            switch tag.type {
            case 18:
                let m = AMF0.metadata(tag.data)
                if let d = m["duration"], d > 0, d < ForeignPacket.maxSeconds { duration = d }
                if let f = m["framerate"], f >= 0.01, f <= 1000 { frameRate = f }
                // Any double can be in there, including NaN: converting it unchecked would crash.
                func size(_ key: String) -> Int { m[key].flatMap { $0 >= 0 && $0 <= 65536 ? Int($0) : nil } ?? 0 }
                meta = (size("width"), size("height"))
            case 9:
                if video == nil || video?.codecPrivate == nil, let t = describeVideo(tag.data, existing: video) { video = t }
                if videoTimes.count < 120, Self.isVideoFrame(tag.data) { videoTimes.append(tag.timestamp) }
            case 8:
                if audio == nil || (audio?.codecID == "A_AAC" && audio?.codecPrivate == nil), let t = describeAudio(tag.data) { audio = t }
            default: break
            }
            let videoReady = video.map { $0.codecPrivate != nil || !ForeignCodecs.needsConfig($0.codecID) } ?? false
            let audioReady = audio.map { $0.codecID != "A_AAC" || $0.codecPrivate != nil } ?? false
            if videoReady, audioReady, videoTimes.count >= 60 { break }
            if lastTimestamp > 20_000, video != nil || audio != nil { break }
        }

        if var v = video {
            if v.width == 0 { v.width = meta.width; v.height = meta.height }
            if let f = frameRate, f > 0 {
                v.defaultDuration = Int64((1e9 / f).rounded())
            } else if videoTimes.count > 4 {
                let deltas = zip(videoTimes, videoTimes.dropFirst()).map { $1 - $0 }.filter { $0 > 0 }.sorted()
                if let median = deltas.isEmpty ? nil : deltas[deltas.count / 2] { v.defaultDuration = median * 1_000_000 }
            }
            tracks.append(v)
        }
        if let a = audio { tracks.append(a) }
        guard !tracks.isEmpty else { throw DemuxError.malformed("no audio or video tags") }
        src.seek(to: firstTag)
    }

    // MARK: - Tags

    private struct Tag {
        var type: UInt8
        var timestamp: Int64 // ms
        var data: Data
    }

    private func readTag() throws -> Tag? {
        while src.remaining >= 11 {
            let h = try src.read(11)
            var c = ByteCursor(h)
            let type = (c.u8() ?? 0) & 0x1F // the top bits are "filter"/reserved
            let size = Int(c.uint(3) ?? 0)
            let low = c.uint(3) ?? 0
            let ext = c.u8() ?? 0
            let timestamp = Int64(Int32(bitPattern: UInt32(ext) << 24 | UInt32(low)))
            guard Int64(size) + 4 <= src.remaining + 4, size < 64 << 20 else { return nil }
            let data = try src.read(size)
            if src.remaining >= 4 { src.skip(4) } // PreviousTagSize
            if type == 8 || type == 9 || type == 18 { return Tag(type: type, timestamp: timestamp, data: data) }
        }
        return nil
    }

    func nextPacket() throws -> ForeignPacket? {
        while let tag = try? readTag() {
            let ns = tag.timestamp * 1_000_000
            switch tag.type {
            case 9:
                guard let (payload, cts, key) = videoPayload(tag.data) else { continue }
                return ForeignPacket(track: Self.videoTrack, pts: ns + cts * 1_000_000, duration: nil, keyframe: key, frames: [payload])
            case 8:
                guard let payload = audioPayload(tag.data) else { continue }
                let frames = audioKind == .mp3 || audioKind == .enhanced(".mp3") ? MPEGAudio.split(payload) : [payload]
                guard !frames.isEmpty else { continue }
                return ForeignPacket(track: Self.audioTrack, pts: ns, duration: nil, keyframe: true, frames: frames)
            default:
                continue
            }
        }
        return nil
    }

    // MARK: - Video

    static func isVideoFrame(_ d: Data) -> Bool {
        guard let b0 = d.first else { return false }
        if b0 & 0x80 != 0 { let pt = b0 & 0x0F; return pt == 1 || pt == 3 }
        if b0 & 0x0F == 7 || b0 & 0x0F == 12 { return d.count > 1 && d[d.startIndex + 1] == 1 }
        return (b0 >> 4) != 5
    }

    private func describeVideo(_ d: Data, existing: ForeignTrack?) -> ForeignTrack? {
        guard d.count >= 2 else { return nil }
        var t = existing ?? ForeignTrack(number: Self.videoTrack, kind: .video, codecID: "")
        let b0 = d[d.startIndex]
        if b0 & 0x80 != 0 {
            guard d.count >= 5 else { return nil }
            let fourcc = String(decoding: d[(d.startIndex + 1)..<(d.startIndex + 5)], as: UTF8.self)
            videoKind = .enhanced(fourcc)
            t.codecID = switch fourcc {
            case "avc1": "V_MPEG4/ISO/AVC"
            case "hvc1": "V_MPEGH/ISO/HEVC"
            case "av01": "V_AV1"
            case "vp09": "V_VP9"
            default: "V_FLV/\(fourcc)"
            }
            if b0 & 0x0F == 0 { t.codecPrivate = Data(d.dropFirst(5)) } // SequenceStart
            return t
        }
        switch b0 & 0x0F {
        case 7, 12:
            videoKind = b0 & 0x0F == 7 ? .legacyAVC : .legacyHEVC
            t.codecID = b0 & 0x0F == 7 ? "V_MPEG4/ISO/AVC" : "V_MPEGH/ISO/HEVC"
            if d[d.startIndex + 1] == 0, d.count > 5 { t.codecPrivate = Data(d.dropFirst(5)) }
        case 2: videoKind = .unsupported; t.codecID = "V_FLV/SORENSON"
        case 3, 6: videoKind = .unsupported; t.codecID = "V_FLV/SCREEN"
        case 4, 5: videoKind = .unsupported; t.codecID = "V_FLV/VP6"
        default: videoKind = .unsupported; t.codecID = "V_FLV/\(b0 & 0x0F)"
        }
        return t
    }

    /// Coded frame bytes, composition offset (ms) and keyframe flag; nil for headers and info frames.
    private func videoPayload(_ d: Data) -> (Data, Int64, Bool)? {
        guard let b0 = d.first, let kind = videoKind else { return nil }
        if b0 & 0x80 != 0 {
            let frameType = (b0 >> 4) & 7
            let packetType = b0 & 0x0F
            guard frameType != 5, d.count > 5 else { return nil }
            var body = Data(d.dropFirst(5))
            var cts: Int64 = 0
            switch packetType {
            case 1:
                if case .enhanced(let f) = kind, f == "avc1" || f == "hvc1" {
                    guard body.count > 3 else { return nil }
                    cts = Self.si24(body)
                    body = Data(body.dropFirst(3))
                }
            case 3: break
            default: return nil
            }
            return (body, cts, frameType == 1)
        }
        let frameType = b0 >> 4
        guard frameType != 5 else { return nil }
        switch kind {
        case .legacyAVC, .legacyHEVC:
            guard d.count > 5, d[d.startIndex + 1] == 1 else { return nil }
            return (Data(d.dropFirst(5)), Self.si24(Data(d.dropFirst(2))), frameType == 1)
        default:
            return (Data(d.dropFirst(1)), 0, frameType == 1)
        }
    }

    static func si24(_ d: Data) -> Int64 {
        guard d.count >= 3 else { return 0 }
        let v = Int32(d[d.startIndex]) << 16 | Int32(d[d.startIndex + 1]) << 8 | Int32(d[d.startIndex + 2])
        return Int64(v & 0x80_0000 != 0 ? v - 0x100_0000 : v)
    }

    // MARK: - Audio

    private func describeAudio(_ d: Data) -> ForeignTrack? {
        guard let b0 = d.first else { return nil }
        var t = ForeignTrack(number: Self.audioTrack, kind: .audio, codecID: "")
        let format = b0 >> 4
        if format == 9 { // Enhanced audio: FourCC
            guard d.count >= 5 else { return nil }
            let fourcc = String(decoding: d[(d.startIndex + 1)..<(d.startIndex + 5)], as: UTF8.self)
            audioKind = .enhanced(fourcc)
            let config = b0 & 0x0F == 0 ? Data(d.dropFirst(5)) : nil
            switch fourcc {
            case "Opus":
                t.codecID = "A_OPUS"
                t.codecPrivate = config
                t.sampleRate = 48000
                t.channels = config.flatMap { $0.count > 9 ? Int($0[$0.startIndex + 9]) : nil } ?? 2
            case "mp4a":
                t.codecID = "A_AAC"
                t.codecPrivate = config
            case ".mp3":
                t.codecID = "A_MPEG/L3"
                if let f = MPEGAudio.header(Data(d.dropFirst(5))) { t.sampleRate = f.sampleRate; t.channels = f.channels }
            case "ac-3": t.codecID = "A_AC3"
            case "ec-3": t.codecID = "A_EAC3"
            case "fLaC": t.codecID = "A_FLAC"; t.codecPrivate = config
            default: t.codecID = "A_FLV/\(fourcc)"
            }
            if t.sampleRate == 0 { t.sampleRate = 48000; t.channels = 2 }
            return t
        }
        let rates: [Double] = [5512.5, 11025, 22050, 44100]
        t.sampleRate = rates[Int(b0 >> 2 & 3)]
        t.bitDepth = b0 & 0x02 != 0 ? 16 : 8
        t.channels = b0 & 0x01 != 0 ? 2 : 1
        switch format {
        case 10:
            audioKind = .aac
            t.codecID = "A_AAC"
            if d.count > 2, d[d.startIndex + 1] == 0 { t.codecPrivate = Data(d.dropFirst(2)) }
        case 2, 14:
            audioKind = .mp3
            t.codecID = "A_MPEG/L3"
            if let f = MPEGAudio.header(Data(d.dropFirst(1))) { t.sampleRate = f.sampleRate; t.channels = f.channels }
        case 0, 3:
            audioKind = .pcm
            t.codecID = "A_PCM/INT/LIT"
        case 7, 8:
            audioKind = format == 7 ? .alaw : .ulaw
            t.codecID = format == 7 ? "A_ALAW" : "A_ULAW"
            t.sampleRate = 8000
        case 1: audioKind = .unsupported; t.codecID = "A_FLV/ADPCM"
        case 4, 5, 6: audioKind = .unsupported; t.codecID = "A_FLV/NELLYMOSER"
        case 11: audioKind = .unsupported; t.codecID = "A_FLV/SPEEX"
        default: audioKind = .unsupported; t.codecID = "A_FLV/\(format)"
        }
        return t
    }

    private func audioPayload(_ d: Data) -> Data? {
        guard let b0 = d.first, let kind = audioKind else { return nil }
        switch kind {
        case .enhanced:
            guard b0 & 0x0F == 1, d.count > 5 else { return nil } // CodedFrames only
            return Data(d.dropFirst(5))
        case .aac:
            guard d.count > 2, d[d.startIndex + 1] == 1 else { return nil }
            return Data(d.dropFirst(2))
        default:
            return d.count > 1 ? Data(d.dropFirst(1)) : nil
        }
    }
}

/// Minimal AMF0 reader for FLV `onMetaData`: returns the numeric properties.
enum AMF0 {
    static func metadata(_ data: Data) -> [String: Double] {
        var c = ByteCursor(data)
        guard c.u8() == 0x02, let n = c.uint(2), let name = c.bytes(Int(n)), String(decoding: name, as: UTF8.self) == "onMetaData" else { return [:] }
        var out: [String: Double] = [:]
        guard let type = c.u8() else { return out }
        if type == 0x08 { _ = c.uint(4) } else if type != 0x03 { return out }
        while c.remaining > 3 {
            guard let klen = c.uint(2) else { break }
            if klen == 0 { break } // object end marker (0x00 0x00 0x09)
            guard let key = c.bytes(Int(klen)) else { break }
            guard let value = skipValue(&c) else { break }
            if let value { out[String(decoding: key, as: UTF8.self)] = value }
        }
        return out
    }

    /// Reads one value; returns .some(number) for numbers, .some(nil) for others, nil when malformed.
    private static func skipValue(_ c: inout ByteCursor, depth: Int = 0) -> Double?? {
        guard depth < 8, let type = c.u8() else { return nil }
        switch type {
        case 0x00:
            guard let bits = c.uint(8) else { return nil }
            return .some(Double(bitPattern: bits))
        case 0x01: return c.u8() == nil ? nil : .some(nil)
        case 0x02:
            guard let n = c.uint(2), c.bytes(Int(n)) != nil else { return nil }
            return .some(nil)
        case 0x0C:
            guard let n = c.uint(4), c.bytes(Int(n)) != nil else { return nil }
            return .some(nil)
        case 0x05, 0x06: return .some(nil)
        case 0x0B:
            guard c.bytes(10) != nil else { return nil }
            return .some(nil)
        case 0x03, 0x08:
            if type == 0x08 { _ = c.uint(4) }
            while true {
                guard let klen = c.uint(2) else { return nil }
                if klen == 0 { _ = c.u8(); return .some(nil) }
                guard c.bytes(Int(klen)) != nil, skipValue(&c, depth: depth + 1) != nil else { return nil }
            }
        case 0x0A:
            guard let count = c.uint(4) else { return nil }
            for _ in 0..<min(count, 100_000) { guard skipValue(&c, depth: depth + 1) != nil else { return nil } }
            return .some(nil)
        default: return nil
        }
    }
}

/// MPEG-1/2/2.5 audio (MP1/MP2/MP3) frame headers.
enum MPEGAudio {
    struct Header {
        var sampleRate: Double
        var channels: Int
        var length: Int
        var samples: Int
    }

    private static let bitrates: [[Int]] = [
        // MPEG-1 L1, L2, L3
        [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
        [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
        // MPEG-2/2.5 L1, L2/L3
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
        [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    ]

    static func header(_ d: Data) -> Header? {
        guard d.count >= 4 else { return nil }
        let b = [d[d.startIndex], d[d.startIndex + 1], d[d.startIndex + 2], d[d.startIndex + 3]]
        guard b[0] == 0xFF, b[1] & 0xE0 == 0xE0 else { return nil }
        let version = Int(b[1] >> 3 & 3) // 3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5
        let layer = 4 - Int(b[1] >> 1 & 3) // 1…3
        let bitrateIndex = Int(b[2] >> 4)
        let rateIndex = Int(b[2] >> 2 & 3)
        guard version != 1, layer >= 1 && layer <= 3, bitrateIndex > 0 && bitrateIndex < 15, rateIndex < 3 else { return nil }
        let padding = Int(b[2] >> 1 & 1)
        let baseRates = [44100.0, 48000, 32000]
        let rate = baseRates[rateIndex] / (version == 3 ? 1 : version == 2 ? 2 : 4)
        let table = version == 3 ? layer - 1 : (layer == 1 ? 3 : 4)
        let kbps = bitrates[table][bitrateIndex]
        let samples: Int
        let length: Int
        switch layer {
        case 1:
            samples = 384
            length = (12 * kbps * 1000 / Int(rate) + padding) * 4
        case 2:
            samples = 1152
            length = 144 * kbps * 1000 / Int(rate) + padding
        default:
            samples = version == 3 ? 1152 : 576
            length = (version == 3 ? 144 : 72) * kbps * 1000 / Int(rate) + padding
        }
        let channels = b[3] >> 6 == 3 ? 1 : 2
        return length >= 4 ? Header(sampleRate: rate, channels: channels, length: length, samples: samples) : nil
    }

    /// Splits a run of MPEG audio frames into individual frames (skipping junk between them).
    static func split(_ d: Data) -> [Data] {
        var out: [Data] = []
        var i = d.startIndex
        while i + 4 <= d.endIndex {
            if let h = header(d[i...]), i + h.length <= d.endIndex {
                out.append(Data(d[i..<(i + h.length)]))
                i += h.length
            } else if out.isEmpty || d[i] != 0xFF {
                i += 1
            } else {
                // A truncated final frame: keep what's there; the decoder conceals it.
                out.append(Data(d[i...]))
                break
            }
        }
        return out
    }
}
