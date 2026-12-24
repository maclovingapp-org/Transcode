import Compression
import Foundation

/// Matroska / WebM demuxer (MKV, MKA, WebM, MK3D).
///
/// Reads the header elements (Info, Tracks, Chapters) up front, then streams Blocks in file order. Handles
/// SimpleBlock and BlockGroup, all three lacing modes, unknown-size Segments and Clusters (browser and live
/// recordings), header stripping and zlib content compression, and truncated files (it stops cleanly at the
/// last complete block).
final class MatroskaDemuxer: ForeignDemuxer {
    private enum ID {
        static let ebml: UInt32 = 0x1A45_DFA3
        static let docType: UInt32 = 0x4282
        static let segment: UInt32 = 0x1853_8067
        static let seekHead: UInt32 = 0x114D_9B74
        static let seek: UInt32 = 0x4DBB
        static let seekID: UInt32 = 0x53AB
        static let seekPosition: UInt32 = 0x53AC
        static let info: UInt32 = 0x1549_A966
        static let timestampScale: UInt32 = 0x2A_D7B1
        static let duration: UInt32 = 0x4489
        static let title: UInt32 = 0x7BA9
        static let tracks: UInt32 = 0x1654_AE6B
        static let trackEntry: UInt32 = 0xAE
        static let trackNumber: UInt32 = 0xD7
        static let trackType: UInt32 = 0x83
        static let flagEnabled: UInt32 = 0xB9
        static let flagDefault: UInt32 = 0x88
        static let flagForced: UInt32 = 0x55AA
        static let defaultDuration: UInt32 = 0x23_E383
        static let name: UInt32 = 0x536E
        static let language: UInt32 = 0x22_B59C
        static let languageBCP47: UInt32 = 0x22_B59D
        static let codecID: UInt32 = 0x86
        static let codecPrivate: UInt32 = 0x63A2
        static let codecDelay: UInt32 = 0x56AA
        static let video: UInt32 = 0xE0
        static let pixelWidth: UInt32 = 0xB0
        static let pixelHeight: UInt32 = 0xBA
        static let displayWidth: UInt32 = 0x54B0
        static let displayHeight: UInt32 = 0x54BA
        static let displayUnit: UInt32 = 0x54B2
        static let flagInterlaced: UInt32 = 0x9A
        static let cropBottom: UInt32 = 0x54AA
        static let cropTop: UInt32 = 0x54BB
        static let cropLeft: UInt32 = 0x54CC
        static let cropRight: UInt32 = 0x54DD
        static let colour: UInt32 = 0x55B0
        static let matrix: UInt32 = 0x55B1
        static let bitsPerChannel: UInt32 = 0x55B2
        static let range: UInt32 = 0x55B9
        static let transfer: UInt32 = 0x55BA
        static let primaries: UInt32 = 0x55BB
        static let maxCLL: UInt32 = 0x55BC
        static let maxFALL: UInt32 = 0x55BD
        static let audio: UInt32 = 0xE1
        static let samplingFrequency: UInt32 = 0xB5
        static let outputSamplingFrequency: UInt32 = 0x78B5
        static let channels: UInt32 = 0x9F
        static let bitDepth: UInt32 = 0x6264
        static let contentEncodings: UInt32 = 0x6D80
        static let contentEncoding: UInt32 = 0x6240
        static let contentEncodingType: UInt32 = 0x5033
        static let contentCompression: UInt32 = 0x5034
        static let contentCompAlgo: UInt32 = 0x4254
        static let contentCompSettings: UInt32 = 0x4255
        static let contentEncryption: UInt32 = 0x5035
        static let cluster: UInt32 = 0x1F43_B675
        static let timestamp: UInt32 = 0xE7
        static let simpleBlock: UInt32 = 0xA3
        static let blockGroup: UInt32 = 0xA0
        static let block: UInt32 = 0xA1
        static let blockDuration: UInt32 = 0x9B
        static let referenceBlock: UInt32 = 0xFB
        static let discardPadding: UInt32 = 0x75A2
        static let cues: UInt32 = 0x1C53_BB6B
        static let tags: UInt32 = 0x1254_C367
        static let attachments: UInt32 = 0x1941_A469
        static let chapters: UInt32 = 0x1043_A770
        static let editionEntry: UInt32 = 0x45B9
        static let editionFlagDefault: UInt32 = 0x45DB
        static let editionFlagHidden: UInt32 = 0x45BD
        static let chapterAtom: UInt32 = 0xB6
        static let chapterTimeStart: UInt32 = 0x91
        static let chapterTimeEnd: UInt32 = 0x92
        static let chapterFlagHidden: UInt32 = 0x98
        static let chapterFlagEnabled: UInt32 = 0x4598
        static let chapterDisplay: UInt32 = 0x80
        static let chapString: UInt32 = 0x85
    }

    /// Elements that live directly in the Segment. Seeing one inside an unknown-size Cluster ends that Cluster.
    private static let topLevel: Set<UInt32> = [ID.cluster, ID.cues, ID.tags, ID.chapters, ID.attachments,
                                                 ID.seekHead, ID.info, ID.tracks]

    private(set) var formatName = "Matroska"
    private(set) var tracks: [ForeignTrack] = []
    private(set) var duration: Double?
    private(set) var title: String?
    private(set) var chapters: [ChapterInfo] = []
    var bytesRead: Int64 { src.position }
    var totalBytes: Int64 { src.size }

    private let src: ByteSource
    private var timestampScale: Int64 = 1_000_000
    private var segmentStart: Int64 = 0
    private var segmentEnd: Int64 = 0
    private var tracksByNumber: [Int: ForeignTrack] = [:]

    // Streaming state.
    private var inCluster = false
    private var clusterEnd: Int64?
    private var clusterTimestamp: Int64 = 0

    /// True when the file starts with an EBML header (cheap check before full parsing).
    static func sniff(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4), d.count == 4 else { return false }
        return d.elementsEqual([0x1A, 0x45, 0xDF, 0xA3])
    }

    init(url: URL) throws {
        src = try ByteSource(url: url)

        // EBML header.
        guard let (id, size) = try readHeader(), id == ID.ebml, let size else { throw DemuxError.notRecognized }
        let header = try src.read(Int(min(size, 1 << 20)))
        let docType = Self.children(header).first { $0.id == ID.docType }.map { Self.string($0.data) } ?? "matroska"
        guard docType == "matroska" || docType == "webm" else { throw DemuxError.notRecognized }
        formatName = docType == "webm" ? "WebM" : "Matroska"

        // Segment.
        var segment: (UInt32, Int64?)?
        while let h = try readHeader() {
            if h.id == ID.segment { segment = h; break }
            guard let s = h.size else { throw DemuxError.malformed("unknown-size element before Segment") }
            src.skip(s)
        }
        guard let segment else { throw DemuxError.malformed("no Segment") }
        segmentStart = src.position
        segmentEnd = segment.1.map { min(src.size, segmentStart + $0) } ?? src.size

        // Header elements up to the first Cluster.
        var seekTargets: [UInt32: Int64] = [:]
        var parsed: Set<UInt32> = []
        var firstCluster: Int64?
        while src.position < segmentEnd {
            let start = src.position
            guard let (id, size) = try readHeader() else { break }
            if id == ID.cluster { firstCluster = start; break }
            guard let size else { throw DemuxError.malformed("unknown-size top-level element") }
            switch id {
            case ID.info, ID.tracks, ID.chapters:
                let payload = try src.read(Int(min(size, 64 << 20)))
                parseTopLevel(id, payload)
                parsed.insert(id)
            case ID.seekHead:
                let payload = try src.read(Int(min(size, 1 << 20)))
                for seek in Self.children(payload) where seek.id == ID.seek {
                    let kids = Self.children(seek.data)
                    guard let target = kids.first(where: { $0.id == ID.seekID }).map({ UInt32(truncatingIfNeeded: Self.uint($0.data)) }),
                          let pos = kids.first(where: { $0.id == ID.seekPosition }).map({ Self.time($0.data) })
                    else { continue }
                    seekTargets[target] = segmentStart + pos
                }
            default:
                src.skip(size)
            }
        }
        // Elements that sit after the Clusters (chapters written last, rare Tracks-after-Cluster files).
        for id in [ID.info, ID.tracks, ID.chapters] where !parsed.contains(id) {
            guard let pos = seekTargets[id], pos >= segmentStart, pos < src.size else { continue }
            src.seek(to: pos)
            if let (found, size) = try? readHeader(), found == id, let size {
                if let payload = try? src.read(Int(min(size, 64 << 20))) { parseTopLevel(id, payload) }
            }
        }
        guard !tracks.isEmpty else { throw DemuxError.malformed("no tracks") }
        src.seek(to: firstCluster ?? segmentEnd)
    }

    // MARK: - Header parsing

    private func parseTopLevel(_ id: UInt32, _ payload: Data) {
        switch id {
        case ID.info: parseInfo(payload)
        case ID.tracks: parseTracks(payload)
        case ID.chapters: parseChapters(payload)
        default: break
        }
    }

    private func parseInfo(_ data: Data) {
        var rawDuration: Double?
        for e in Self.children(data) {
            switch e.id {
            case ID.timestampScale: timestampScale = max(1, Self.time(e.data))
            case ID.duration: rawDuration = Self.float(e.data)
            case ID.title: title = Self.string(e.data)
            default: break
            }
        }
        if let rawDuration, rawDuration > 0 {
            let seconds = rawDuration * Double(timestampScale) / 1e9
            if seconds.isFinite, seconds < ForeignPacket.maxSeconds { duration = seconds }
        }
    }

    private func parseTracks(_ data: Data) {
        for entry in Self.children(data) where entry.id == ID.trackEntry {
            var t = ForeignTrack(number: 0, kind: .other, codecID: "")
            var lang: String? = "eng" // Matroska's default when the element is absent.
            var bcp47: String?
            for e in Self.children(entry.data) {
                switch e.id {
                case ID.trackNumber: t.number = Self.int32(e.data)
                case ID.trackType:
                    switch Self.uint(e.data) {
                    case 1: t.kind = .video
                    case 2: t.kind = .audio
                    case 17: t.kind = .subtitle
                    default: t.kind = .other
                    }
                case ID.flagEnabled: t.isEnabled = Self.uint(e.data) != 0
                case ID.flagDefault: t.isDefault = Self.uint(e.data) != 0
                case ID.flagForced: t.isForced = Self.uint(e.data) != 0
                case ID.defaultDuration:
                    let ns = Self.time(e.data)
                    t.defaultDuration = ns > 0 && ns <= ForeignPacket.maxDuration ? ns : nil
                case ID.name: t.name = Self.string(e.data)
                case ID.language: lang = Self.string(e.data)
                case ID.languageBCP47: bcp47 = Self.string(e.data)
                case ID.codecID: t.codecID = Self.string(e.data)
                case ID.codecPrivate: t.codecPrivate = e.data
                case ID.codecDelay: t.codecDelay = Self.time(e.data)
                case ID.video: parseVideo(e.data, into: &t)
                case ID.audio: parseAudio(e.data, into: &t)
                case ID.contentEncodings: parseEncodings(e.data, into: &t)
                default: break
                }
            }
            if let bcp47, let primary = bcp47.split(separator: "-").first.map(String.init) {
                lang = LanguageCodes.iso639_2(fromBCP47: primary) ?? lang
            }
            t.language = (lang == "und" || lang?.isEmpty == true) ? nil : lang.map(LanguageCodes.terminology)
            guard t.number > 0, tracksByNumber[t.number] == nil else { continue }
            tracks.append(t)
            tracksByNumber[t.number] = t
        }
    }

    private func parseVideo(_ data: Data, into t: inout ForeignTrack) {
        var unit = 0
        for e in Self.children(data) {
            switch e.id {
            case ID.pixelWidth: t.width = Self.int32(e.data)
            case ID.pixelHeight: t.height = Self.int32(e.data)
            case ID.displayWidth: t.displayWidth = Self.int32(e.data)
            case ID.displayHeight: t.displayHeight = Self.int32(e.data)
            case ID.displayUnit: unit = Self.int32(e.data)
            case ID.flagInterlaced: t.interlaced = Self.uint(e.data) == 1
            case ID.cropTop: t.crop.top = Self.int32(e.data)
            case ID.cropBottom: t.crop.bottom = Self.int32(e.data)
            case ID.cropLeft: t.crop.left = Self.int32(e.data)
            case ID.cropRight: t.crop.right = Self.int32(e.data)
            case ID.colour:
                var c = ForeignTrack.Colour()
                for k in Self.children(e.data) {
                    let v = Self.int32(k.data)
                    switch k.id {
                    case ID.matrix: c.matrix = v
                    case ID.primaries: c.primaries = v
                    case ID.transfer: c.transfer = v
                    case ID.range: c.range = v
                    case ID.bitsPerChannel: c.bitsPerChannel = v
                    case ID.maxCLL: c.maxCLL = v
                    case ID.maxFALL: c.maxFALL = v
                    default: break
                    }
                }
                t.colour = c
            default: break
            }
        }
        // Display size only describes an aspect ratio when the unit is pixels (0) or "aspect ratio" (3).
        if unit != 0 && unit != 3 { t.displayWidth = nil; t.displayHeight = nil }
    }

    private func parseAudio(_ data: Data, into t: inout ForeignTrack) {
        t.sampleRate = 8000
        t.channels = 1
        for e in Self.children(data) {
            switch e.id {
            case ID.samplingFrequency: t.sampleRate = Self.float(e.data)
            case ID.outputSamplingFrequency: t.outputSampleRate = Self.float(e.data)
            case ID.channels: t.channels = Self.int32(e.data)
            case ID.bitDepth: t.bitDepth = Self.int32(e.data)
            default: break
            }
        }
    }

    private func parseEncodings(_ data: Data, into t: inout ForeignTrack) {
        for enc in Self.children(data) where enc.id == ID.contentEncoding {
            var type: UInt64 = 0
            var algo: UInt64 = 0
            var settings: Data?
            var hasCompression = false
            for e in Self.children(enc.data) {
                switch e.id {
                case ID.contentEncodingType: type = Self.uint(e.data)
                case ID.contentEncryption: t.unsupportedEncoding = true
                case ID.contentCompression:
                    hasCompression = true
                    for k in Self.children(e.data) {
                        if k.id == ID.contentCompAlgo { algo = Self.uint(k.data) }
                        if k.id == ID.contentCompSettings { settings = k.data }
                    }
                default: break
                }
            }
            if type == 1 { t.unsupportedEncoding = true; continue }
            guard hasCompression else { continue }
            switch algo {
            case 0: t.zlibCompressed = true
            case 3: t.strippedHeader = settings
            default: t.unsupportedEncoding = true // bzlib / lzo1x: practically unused
            }
        }
    }

    private func parseChapters(_ data: Data) {
        let editions = Self.children(data).filter { $0.id == ID.editionEntry }
        func flag(_ e: Data, _ id: UInt32) -> Bool? {
            Self.children(e).first { $0.id == id }.map { Self.uint($0.data) != 0 }
        }
        let visible = editions.filter { flag($0.data, ID.editionFlagHidden) != true }
        guard let edition = visible.first(where: { flag($0.data, ID.editionFlagDefault) == true }) ?? visible.first else { return }
        var list: [(title: String, start: Double, end: Double?)] = []
        for atom in Self.children(edition.data) where atom.id == ID.chapterAtom {
            var start: Double?
            var end: Double?
            var name: String?
            var hidden = false
            var enabled = true
            for e in Self.children(atom.data) {
                switch e.id {
                case ID.chapterTimeStart: start = Double(Self.uint(e.data)) / 1e9
                case ID.chapterTimeEnd: end = Double(Self.uint(e.data)) / 1e9
                case ID.chapterFlagHidden: hidden = Self.uint(e.data) != 0
                case ID.chapterFlagEnabled: enabled = Self.uint(e.data) != 0
                case ID.chapterDisplay:
                    if name == nil { name = Self.children(e.data).first { $0.id == ID.chapString }.map { Self.string($0.data) } }
                default: break
                }
            }
            guard let start, !hidden, enabled else { continue }
            list.append((name ?? "Chapter \(list.count + 1)", start, end))
        }
        list.sort { $0.start < $1.start }
        chapters = list.enumerated().map { i, c in
            let next = i + 1 < list.count ? list[i + 1].start : (c.end ?? duration ?? c.start)
            return ChapterInfo(title: c.title, start: c.start, duration: max(0, (c.end ?? next) - c.start))
        }
    }

    // MARK: - Streaming

    func nextPacket() throws -> ForeignPacket? {
        while true {
            if src.position >= segmentEnd { return nil }
            if inCluster, let end = clusterEnd, src.position >= end { inCluster = false }
            let start = src.position
            // A header that can't be read means the file is truncated: end cleanly.
            guard let header = try? readHeader() else { return nil }
            let (id, size) = header

            if !inCluster || (clusterEnd == nil && Self.topLevel.contains(id)) {
                if id == ID.cluster {
                    inCluster = true
                    clusterEnd = size.map { min(segmentEnd, src.position + $0) }
                    clusterTimestamp = 0
                    continue
                }
                inCluster = false
                guard let size else { return nil }
                src.skip(size)
                continue
            }

            guard let size else { return nil } // unknown size inside a cluster: give up gracefully
            if start + Int64(size) > src.size + 64 { return nil }
            if size > Self.maxBlock { src.skip(size); continue }
            switch id {
            case ID.timestamp:
                guard let d = try? src.read(Int(size)) else { return nil }
                clusterTimestamp = Self.time(d)
            case ID.simpleBlock:
                guard let d = try? src.read(Int(size)) else { return nil }
                if let p = try parseBlock(d, simple: true, duration: nil, reference: false, discard: nil) { return p }
            case ID.blockGroup:
                guard let d = try? src.read(Int(size)) else { return nil }
                var block: Data?
                var duration: Int64?
                var hasReference = false
                var discard: Int64?
                for e in Self.children(d) {
                    switch e.id {
                    case ID.block: block = e.data
                    case ID.blockDuration: duration = Self.time(e.data)
                    case ID.referenceBlock: hasReference = true
                    case ID.discardPadding: discard = Self.int(e.data)
                    default: break
                    }
                }
                if let block, let p = try parseBlock(block, simple: false, duration: duration, reference: hasReference, discard: discard) {
                    return p
                }
            default:
                src.skip(size)
            }
        }
    }

    private func parseBlock(_ data: Data, simple: Bool, duration: Int64?, reference: Bool, discard: Int64?) throws -> ForeignPacket? {
        var c = ByteCursor(data)
        guard let (trackNum, _, _) = c.vint(keepMarker: false),
              let rawTC = c.uint(2), let flags = c.u8(),
              let track = tracksByNumber[Int(clamping: trackNum)] else { return nil }
        let relative = Int64(Int16(bitPattern: UInt16(rawTC)))
        let keyframe = simple ? (flags & 0x80) != 0 : !reference

        var frames: [Data] = []
        let lacing = (flags >> 1) & 3
        if lacing == 0 {
            frames = [c.bytes(c.remaining) ?? Data()]
        } else {
            guard let countMinusOne = c.u8() else { return nil }
            let count = Int(countMinusOne) + 1
            var sizes: [Int] = []
            switch lacing {
            case 1: // Xiph
                for _ in 0..<(count - 1) {
                    var s = 0
                    while let b = c.u8() {
                        s += Int(b)
                        if b != 255 { break }
                    }
                    sizes.append(s)
                }
            case 3: // EBML
                guard let (first, _, _) = c.vint(keepMarker: false) else { return nil }
                // Sizes must fit in the block, which also keeps the running sum far from overflowing.
                guard first <= UInt64(c.remaining) else { return nil }
                sizes.append(Int(first))
                for _ in 0..<max(0, count - 2) {
                    guard let (raw, len, _) = c.vint(keepMarker: false) else { return nil }
                    let bias = (Int64(1) << (7 * len - 1)) - 1
                    let next = sizes[sizes.count - 1] + Int(Int64(raw) - bias)
                    guard next >= 0, next <= data.count else { return nil }
                    sizes.append(next)
                }
            default: // fixed
                let each = c.remaining / count
                sizes = Array(repeating: each, count: count - 1)
            }
            let used = sizes.reduce(0, +)
            guard used <= c.remaining, sizes.allSatisfy({ $0 >= 0 }) else { return nil }
            sizes.append(c.remaining - used)
            for s in sizes {
                guard let f = c.bytes(s) else { return nil }
                frames.append(f)
            }
        }

        if let strip = track.strippedHeader { frames = frames.map { strip + $0 } }
        if track.zlibCompressed { frames = frames.compactMap(Self.inflate) }
        frames.removeAll(where: \.isEmpty)

        // A time no real file has means a damaged block: drop it.
        let (pts, overflow) = (clusterTimestamp + relative).multipliedReportingOverflow(by: timestampScale)
        guard !frames.isEmpty, !overflow, pts.magnitude <= UInt64(ForeignPacket.maxTime) else { return nil }
        var dur = duration.flatMap { d -> Int64? in
            let (ns, tooLong) = d.multipliedReportingOverflow(by: timestampScale)
            return tooLong || ns > ForeignPacket.maxDuration ? nil : ns
        }
        if dur == nil, let dd = track.defaultDuration { dur = dd * Int64(frames.count) }
        return ForeignPacket(track: track.number, pts: pts, duration: dur, keyframe: keyframe, frames: frames,
                             discardPadding: discard)
    }

    // MARK: - EBML primitives

    /// Reads an element ID and size at the current position. Size is nil for "unknown".
    private func readHeader() throws -> (id: UInt32, size: Int64?)? {
        guard !src.isAtEnd else { return nil }
        let first = try src.readByte()
        var len = 1
        var mask: UInt8 = 0x80
        while len <= 4 && first & mask == 0 { len += 1; mask >>= 1 }
        guard len <= 4 else { throw DemuxError.malformed("bad element ID") }
        var id = UInt32(first)
        for _ in 1..<len { id = id << 8 | UInt32(try src.readByte()) }

        let s0 = try src.readByte()
        var slen = 1
        var smask: UInt8 = 0x80
        while slen <= 8 && s0 & smask == 0 { slen += 1; smask >>= 1 }
        guard slen <= 8 else { throw DemuxError.malformed("bad element size") }
        var size = UInt64(s0 & (smask &- 1))
        var allOnes = size == UInt64(smask &- 1)
        for _ in 1..<slen {
            let b = try src.readByte()
            size = size << 8 | UInt64(b)
            allOnes = allOnes && b == 0xFF
        }
        return (id, allOnes ? nil : Int64(size))
    }

    static func children(_ data: Data) -> [(id: UInt32, data: Data)] {
        var c = ByteCursor(data)
        var out: [(UInt32, Data)] = []
        while !c.isAtEnd {
            guard let (id, _, _) = c.vint(keepMarker: true), let (size, _, unknown) = c.vint(keepMarker: false) else { break }
            let n = unknown ? c.remaining : Int(min(UInt64(c.remaining), size))
            guard let payload = c.bytes(n) else { break }
            out.append((UInt32(truncatingIfNeeded: id), payload))
        }
        return out
    }

    static func uint(_ d: Data) -> UInt64 { d.prefix(8).reduce(0) { $0 << 8 | UInt64($1) } }

    /// An unsigned element used as a time or tick count, kept well inside Int64 so sums can't overflow.
    static func time(_ d: Data) -> Int64 { Int64(min(uint(d), UInt64(ForeignPacket.maxTime))) }

    /// An unsigned element used as a size, count or code point.
    static func int32(_ d: Data) -> Int { Int(min(uint(d), UInt64(Int32.max))) }

    static func int(_ d: Data) -> Int64 {
        guard let first = d.first else { return 0 }
        var v: Int64 = first & 0x80 != 0 ? -1 : 0
        for b in d.prefix(8) { v = v << 8 | Int64(b) }
        return v
    }

    static func float(_ d: Data) -> Double {
        switch d.count {
        case 4: Double(Float(bitPattern: UInt32(truncatingIfNeeded: uint(d))))
        case 8: Double(bitPattern: uint(d))
        default: 0
        }
    }

    static func string(_ d: Data) -> String {
        String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Larger than any real compressed frame that a Matroska file stores with zlib.
    static let maxInflatedFrame = 64 << 20
    /// Larger than any real frame or audio block. Bigger ones are skipped instead of read into memory.
    static let maxBlock: Int64 = 512 << 20

    static func inflate(_ d: Data) -> Data? {
        // Matroska stores zlib streams (2-byte header); NSData's .zlib is raw DEFLATE.
        // Decoded in steps so a tiny block can't expand into gigabytes (a decompression bomb).
        guard d.count > 2 else { return nil }
        var out = Data()
        do {
            var offset = d.startIndex + 2
            let filter = try InputFilter(.decompress, using: .zlib, bufferCapacity: 1 << 16) { n -> Data? in
                let end = min(offset + n, d.endIndex)
                defer { offset = end }
                return offset < end ? Data(d[offset..<end]) : nil
            }
            while let chunk = try filter.readData(ofLength: 1 << 16), !chunk.isEmpty {
                out.append(chunk)
                if out.count > maxInflatedFrame { return nil }
            }
        } catch {
            return nil
        }
        return out
    }
}

extension ByteCursor {
    /// EBML variable-length integer. Returns the value, its byte length, and whether it was all ones (unknown).
    mutating func vint(keepMarker: Bool) -> (UInt64, Int, Bool)? {
        guard let first = u8() else { return nil }
        var len = 1
        var mask: UInt8 = 0x80
        while len <= 8 && first & mask == 0 { len += 1; mask >>= 1 }
        guard len <= 8 else { return nil }
        var v = UInt64(keepMarker ? first : first & (mask &- 1))
        var allOnes = (first & (mask &- 1)) == (mask &- 1)
        for _ in 1..<len {
            guard let b = u8() else { return nil }
            v = v << 8 | UInt64(b)
            allOnes = allOnes && b == 0xFF
        }
        return (v, len, allOnes)
    }
}

enum LanguageCodes {
    /// Common ISO 639-1 → ISO 639-2/T codes (what QuickTime track languages use).
    static let twoToThree: [String: String] = [
        "en": "eng", "fr": "fra", "de": "deu", "es": "spa", "it": "ita", "pt": "por", "nl": "nld", "sv": "swe",
        "no": "nor", "nb": "nob", "da": "dan", "fi": "fin", "pl": "pol", "cs": "ces", "sk": "slk", "hu": "hun",
        "ro": "ron", "el": "ell", "tr": "tur", "ru": "rus", "uk": "ukr", "bg": "bul", "sr": "srp", "hr": "hrv",
        "sl": "slv", "he": "heb", "ar": "ara", "fa": "fas", "hi": "hin", "bn": "ben", "ur": "urd", "ta": "tam",
        "te": "tel", "th": "tha", "vi": "vie", "id": "ind", "ms": "msa", "zh": "zho", "ja": "jpn", "ko": "kor",
        "ca": "cat", "eu": "eus", "gl": "glg", "is": "isl", "et": "est", "lv": "lav", "lt": "lit", "fil": "fil",
    ]

    /// Matroska uses ISO 639-2/B ("fre", "ger"); QuickTime and Apple's APIs use 639-2/T ("fra", "deu").
    static let bibliographicToTerminology: [String: String] = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho", "cze": "ces", "dut": "nld", "fre": "fra",
        "geo": "kat", "ger": "deu", "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri", "may": "msa", "per": "fas",
        "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
    ]

    static func terminology(_ code: String) -> String {
        let c = code.lowercased()
        return bibliographicToTerminology[c] ?? c
    }

    static func iso639_2(fromBCP47 primary: String) -> String? {
        let p = primary.lowercased()
        if p.count == 3 { return p == "und" ? nil : p }
        return twoToThree[p]
    }
}
