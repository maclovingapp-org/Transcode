import Foundation

/// Ogg demuxer (.ogg, .oga, .opus, .ogv): Opus, Vorbis and FLAC audio; Theora/Speex are recognised so they can be
/// refused by name. Packets are reassembled across pages; timing comes from packet durations (Opus, FLAC) or
/// the stream's position (Vorbis, which is continuous by construction).
final class OggDemuxer: ForeignDemuxer {
    let formatName = "Ogg"
    private(set) var tracks: [ForeignTrack] = []
    private(set) var duration: Double?
    private(set) var title: String?
    let chapters: [ChapterInfo] = []
    var bytesRead: Int64 { src.position }
    var totalBytes: Int64 { src.size }

    private enum Codec { case opus, vorbis, flac, other }

    private final class Stream {
        let serial: UInt32
        let number: Int
        var codec: Codec = .other
        var headersLeft = 0
        var headers: [Data] = []
        var partial = Data()
        var rate: Double = 48000
        var preSkip: Int64 = 0
        /// Samples (at `rate`) presented so far, including the start offset.
        var position: Int64 = 0
        var started = false
        var finished = false
        init(serial: UInt32, number: Int) {
            self.serial = serial
            self.number = number
        }
    }

    private let src: ByteSource
    private var streams: [UInt32: Stream] = [:]
    private var ready: [ForeignPacket] = []
    private var firstDataPage: Int64 = 0

    static func sniff(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4), d.count == 4 else { return false }
        return d.elementsEqual([0x4F, 0x67, 0x67, 0x53]) // "OggS"
    }

    init(url: URL) throws {
        src = try ByteSource(url: url)
        // Header pages: beginning-of-stream pages, then each stream's header packets.
        var pagesRead = 0
        while pagesRead < 500, let page = try readPage() {
            pagesRead += 1
            if page.bos, streams[page.serial] == nil {
                streams[page.serial] = Stream(serial: page.serial, number: streams.count + 1)
            }
            guard let s = streams[page.serial] else { continue }
            for packet in packets(of: page, stream: s) where s.headersLeft != 0 || s.headers.isEmpty {
                takeHeader(packet, stream: s)
            }
            if streams.values.allSatisfy({ !$0.headers.isEmpty && $0.headersLeft == 0 }) {
                firstDataPage = src.position
                break
            }
        }
        guard !streams.isEmpty else { throw DemuxError.malformed("no Ogg streams") }
        for s in streams.values.sorted(by: { $0.number < $1.number }) {
            if let t = track(for: s) { tracks.append(t) }
        }
        guard !tracks.isEmpty else { throw DemuxError.malformed("no usable Ogg streams") }
        duration = lastGranuleDuration()
        src.seek(to: firstDataPage)
        for s in streams.values { s.partial = Data() }
    }

    // MARK: - Pages and packets

    private struct Page {
        var serial: UInt32
        var granule: Int64
        var bos: Bool
        var eos: Bool
        var continued: Bool
        var segments: [Int]
        var body: Data
    }

    private func readPage() throws -> Page? {
        // Resynchronise on "OggS" (damaged files, junk between pages).
        var scanned = 0
        while src.remaining >= 27 {
            guard try src.readByte() == 0x4F else { scanned += 1; if scanned > 1 << 20 { return nil }; continue }
            guard try src.readByte() == 0x67, try src.readByte() == 0x67, try src.readByte() == 0x53 else { continue }
            let h = try src.read(23)
            var c = ByteCursor(h)
            _ = c.u8() // version
            let type = c.u8() ?? 0
            let granule = Int64(bitPattern: c.uintLE(8) ?? 0)
            let serial = UInt32(c.uintLE(4) ?? 0)
            _ = c.uintLE(4) // sequence
            _ = c.uintLE(4) // CRC
            let count = Int(c.u8() ?? 0)
            guard src.remaining >= Int64(count) else { return nil }
            let lacing = try src.read(count)
            let segments = lacing.map(Int.init)
            let size = segments.reduce(0, +)
            guard src.remaining >= Int64(size) else { return nil }
            let body = try src.read(size)
            return Page(serial: serial, granule: granule, bos: type & 0x02 != 0, eos: type & 0x04 != 0,
                        continued: type & 0x01 != 0, segments: segments, body: body)
        }
        return nil
    }

    /// Completed packets from a page; the trailing unfinished one stays in the stream's buffer.
    private func packets(of page: Page, stream s: Stream) -> [Data] {
        var out: [Data] = []
        if !page.continued { s.partial = Data() }
        var offset = page.body.startIndex
        var current = s.partial
        s.partial = Data() // the only reference, so appending doesn't copy what's there already
        for seg in page.segments {
            current.append(page.body[offset..<(offset + seg)])
            offset += seg
            if seg < 255 {
                out.append(current)
                current = Data()
            }
        }
        s.partial = current
        return out
    }

    private func takeHeader(_ p: Data, stream s: Stream) {
        if s.headers.isEmpty {
            if p.starts(with: Array("OpusHead".utf8)) {
                s.codec = .opus
                s.headersLeft = 1 // OpusTags
                s.rate = 48000
                if p.count >= 12 { s.preSkip = Int64(p[p.startIndex + 10]) | Int64(p[p.startIndex + 11]) << 8 }
            } else if p.starts(with: [0x01] + Array("vorbis".utf8)) {
                s.codec = .vorbis
                s.headersLeft = 2 // comment, setup
                if p.count >= 16 { s.rate = Double(UInt32(p[p.startIndex + 12]) | UInt32(p[p.startIndex + 13]) << 8 | UInt32(p[p.startIndex + 14]) << 16 | UInt32(p[p.startIndex + 15]) << 24) }
            } else if p.starts(with: [0x7F] + Array("FLAC".utf8)), p.count >= 51 {
                s.codec = .flac
                s.headersLeft = Int(p[p.startIndex + 7]) << 8 | Int(p[p.startIndex + 8])
                // STREAMINFO sample rate: 20 bits at byte 18 of the block (offset 9 + 4 + 10).
                let i = p.startIndex + 9 + 4 + 4 + 10
                s.rate = Double(Int(p[i]) << 12 | Int(p[i + 1]) << 4 | Int(p[i + 2]) >> 4)
            } else {
                s.codec = .other
                s.headersLeft = 0
            }
            s.headers.append(p)
            return
        }
        s.headers.append(p)
        s.headersLeft -= 1
        // Vorbis comments (Opus/Vorbis): TITLE.
        if title == nil, (s.codec == .opus && p.starts(with: Array("OpusTags".utf8))) || (s.codec == .vorbis && p.first == 0x03) {
            title = Self.comment("TITLE", in: Data(p.dropFirst(s.codec == .opus ? 8 : 7)))
        }
    }

    private func track(for s: Stream) -> ForeignTrack? {
        guard let id = s.headers.first else { return nil }
        var t = ForeignTrack(number: s.number, kind: .audio, codecID: "")
        t.language = nil
        switch s.codec {
        case .opus:
            t.codecID = "A_OPUS"
            t.codecPrivate = id
            t.sampleRate = 48000
            t.channels = id.count > 9 ? Int(id[id.startIndex + 9]) : 2
            t.codecDelay = s.preSkip * 1_000_000_000 / 48000
        case .vorbis:
            t.codecID = "A_VORBIS"
            t.sampleRate = s.rate
            t.channels = id.count > 11 ? Int(id[id.startIndex + 11]) : 2
            t.codecPrivate = Self.xiphLace(s.headers.prefix(3).map { $0 })
        case .flac:
            t.codecID = "A_FLAC"
            t.sampleRate = s.rate
            t.codecPrivate = Data(id.dropFirst(9)) // "fLaC" + STREAMINFO
            if id.count > 9 + 4 + 13 { t.channels = Int(id[id.startIndex + 9 + 4 + 4 + 12] >> 1 & 0x07) + 1 }
        case .other:
            if id.starts(with: [0x80] + Array("theora".utf8)) {
                t.kind = .video
                t.codecID = "V_THEORA"
            } else if id.starts(with: Array("Speex   ".utf8)) {
                t.codecID = "A_SPEEX"
            } else if id.starts(with: [0x80] + Array("daala".utf8)) || id.starts(with: Array("\u{1}video".utf8)) {
                t.kind = .video
                t.codecID = "V_OGG/OTHER"
            } else {
                return nil
            }
        }
        return t
    }

    func nextPacket() throws -> ForeignPacket? {
        while ready.isEmpty {
            guard let page = try readPage() else { return nil }
            guard let s = streams[page.serial], !s.finished, s.codec != .other, s.rate >= 1 else { continue }
            let done = packets(of: page, stream: s)
            if !s.started, page.granule >= 0, nanoseconds(page.granule, s) != nil, !done.isEmpty {
                // Start offset: the page's end position minus what its packets contribute.
                let known = done.map { durationOf($0, s) }
                if known.allSatisfy({ $0 != nil }) {
                    s.position = max(0, page.granule - known.reduce(0) { $0 + ($1 ?? 0) })
                }
                s.started = true
            }
            for p in done where !p.isEmpty {
                let samples = durationOf(p, s)
                guard let pts = nanoseconds(s.position, s) else { continue }
                ready.append(ForeignPacket(track: s.number, pts: pts, duration: samples.flatMap { nanoseconds($0, s) },
                                           keyframe: true, frames: [p], continuous: s.codec == .vorbis))
                if let samples { s.position += samples }
            }
            if s.codec == .vorbis, page.granule > 0, nanoseconds(page.granule, s) != nil { s.position = page.granule } // resync on page boundaries
            if page.eos { s.finished = true }
        }
        return ready.removeFirst()
    }

    /// Samples as nanoseconds; nil for positions no real file has (damaged pages).
    private func nanoseconds(_ samples: Int64, _ s: Stream) -> Int64? {
        let ns = Double(samples) * 1e9 / s.rate
        guard ns.magnitude <= Double(ForeignPacket.maxTime) else { return nil }
        let rate = Int64(s.rate)
        return samples / rate * 1_000_000_000 + samples % rate * 1_000_000_000 / rate
    }

    private func durationOf(_ p: Data, _ s: Stream) -> Int64? {
        switch s.codec {
        case .opus: Int64(ForeignCodecs.opusSamples(p))
        case .flac: FLACFrame.blockSize(p).map(Int64.init)
        default: nil
        }
    }

    // MARK: - Helpers

    private func lastGranuleDuration() -> Double? {
        guard let audio = streams.values.first(where: { $0.codec != .other && $0.rate >= 1 }) else { return nil }
        let save = src.position
        defer { src.seek(to: save) }
        src.seek(to: max(0, src.size - 256 << 10))
        var last: Int64?
        while let page = try? readPage() {
            if page.serial == audio.serial, page.granule > 0, nanoseconds(page.granule, audio) != nil { last = page.granule }
        }
        guard let last else { return nil }
        let preSkip = audio.codec == .opus ? audio.preSkip : 0
        return Double(max(0, last - preSkip)) / audio.rate
    }

    /// Matroska-style Xiph lacing of the three Vorbis headers (what `A_VORBIS` CodecPrivate holds).
    static func xiphLace(_ packets: [Data]) -> Data {
        var d = Data([UInt8(max(0, packets.count - 1))])
        for p in packets.dropLast() {
            var n = p.count
            while n >= 255 { d.append(255); n -= 255 }
            d.append(UInt8(n))
        }
        packets.forEach { d.append($0) }
        return d
    }

    /// A field from a Vorbis comment block (vendor string, then "KEY=value" entries).
    static func comment(_ key: String, in d: Data) -> String? {
        var c = ByteCursor(d)
        guard let vendor = c.uintLE(4), c.bytes(Int(vendor)) != nil, let count = c.uintLE(4) else { return nil }
        for _ in 0..<min(count, 1000) {
            guard let n = c.uintLE(4), let raw = c.bytes(Int(n)) else { return nil }
            let entry = String(decoding: raw, as: UTF8.self)
            if let eq = entry.firstIndex(of: "="), entry[..<eq].uppercased() == key {
                return String(entry[entry.index(after: eq)...])
            }
        }
        return nil
    }
}

/// FLAC frame header: the number of samples in a frame.
enum FLACFrame {
    static func blockSize(_ frame: Data) -> Int? {
        guard frame.count >= 6, frame[frame.startIndex] == 0xFF, frame[frame.startIndex + 1] & 0xFE == 0xF8 else { return nil }
        let code = Int(frame[frame.startIndex + 2] >> 4)
        switch code {
        case 1: return 192
        case 2...5: return 576 << (code - 2)
        case 8...15: return 256 << (code - 8)
        case 6, 7:
            // The UTF-8-style coded frame/sample number comes first, then an 8- or 16-bit (size - 1).
            var i = frame.startIndex + 4
            let lead = frame[i]
            var extra = 0
            var mask: UInt8 = 0x80
            while lead & mask != 0 && extra < 7 { extra += 1; mask >>= 1 }
            i += max(1, extra)
            guard i + (code == 6 ? 1 : 2) <= frame.endIndex else { return nil }
            return code == 6 ? Int(frame[i]) + 1 : (Int(frame[i]) << 8 | Int(frame[i + 1])) + 1
        default: return nil
        }
    }
}
