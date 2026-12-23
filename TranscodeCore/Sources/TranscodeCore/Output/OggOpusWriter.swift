import AudioToolbox
import Foundation

extension ContainerRewriter {
    /// Ogg Opus (RFC 7845) from a CAF holding Opus packets, as AVAssetWriter writes them with `kAudioFormatOpus`.
    ///
    /// Mono and stereo use channel mapping family 0. More channels need the stream layout from an `OpusHead` cookie;
    /// AudioToolbox's own CAF cookie doesn't carry it, so such files are refused.
    public static func writeOggOpus(fromCAF source: URL, to url: URL, metadata: RewrapMetadata) throws {
        let reader = try CAFPacketReader(url: source, expecting: kAudioFormatOpus, name: "Opus")
        let channels = Int(max(1, reader.format.mChannelsPerFrame))
        let table = reader.packetTable
        // AudioToolbox records no priming for Opus in CAF; its encoder's lookahead is 312 samples.
        let preSkip = Int(table.map { $0.mPrimingFrames > 0 ? Int64($0.mPrimingFrames) : 312 } ?? 312)
        guard let head = OpusHeader.make(channels: channels, preSkip: preSkip, inputRate: 48000, cookie: reader.cookie) else {
            throw TranscodeError.invalidSettings("Ogg Opus with \(channels) channels (only mono and stereo are supported)")
        }

        var entries = metadata.vorbisEntries
        if let art = metadata.artwork, !art.isEmpty {
            entries.append("METADATA_BLOCK_PICTURE=" + pictureBlock(art, mime: metadata.artworkMIMEType).base64EncodedString())
        }

        let out = try OutputFile(url: url)
        var ogg = OggPageWriter(serial: UInt32.random(in: 1...UInt32.max)) { try out.write($0) }
        try ogg.add(head, granule: 0)
        try ogg.flush(bos: true)
        try ogg.add(Data("OpusTags".utf8) + vorbisComment(entries), granule: 0)
        try ogg.flush()

        // Last granule = pre-skip + valid samples: the decoder trims the padding at the end.
        let framesPerPacket = Int(reader.format.mFramesPerPacket)
        var position: Int64 = 0
        var index: Int64 = 0
        var pageSamples = 0
        let count = reader.packetCount
        var endGranule: Int64?
        if let t = table, t.mNumberValidFrames > 0 { endGranule = Int64(preSkip) + t.mNumberValidFrames }
        try reader.forEachPacket(control: nil) { packet, frames in
            let n = ForeignCodecs.opusSamples(packet)
            let samples = n > 0 ? n : (frames > 0 ? frames : framesPerPacket)
            position += Int64(samples)
            index += 1
            let last = index == count
            try ogg.add(packet, granule: last ? min(position, endGranule ?? position) : position)
            pageSamples += samples
            if last {
                try ogg.flush(eos: true)
            } else if pageSamples >= 48000 {
                try ogg.flush()
                pageSamples = 0
            }
        }
        if index == 0 { try ogg.flush(eos: true) }
        try out.close()
    }
}

enum OpusHeader {
    /// An `OpusHead` packet. A cookie that already is one keeps its channel mapping (multichannel); otherwise only
    /// mono/stereo (mapping family 0) can be described.
    static func make(channels: Int, preSkip: Int, inputRate: UInt32, cookie: Data?) -> Data? {
        if let c = cookie, c.count >= 19, c.starts(with: Array("OpusHead".utf8)) {
            var h = Data(c)
            h[10] = UInt8(preSkip & 0xFF)
            h[11] = UInt8(preSkip >> 8 & 0xFF)
            return h
        }
        guard (1...2).contains(channels) else { return nil }
        var h = Data("OpusHead".utf8)
        h.append(1) // version
        h.append(UInt8(channels))
        h.append(contentsOf: [UInt8(preSkip & 0xFF), UInt8(preSkip >> 8 & 0xFF)])
        withUnsafeBytes(of: inputRate.littleEndian) { h.append(contentsOf: $0) }
        h.append(contentsOf: [0, 0]) // output gain
        h.append(0) // mapping family 0
        return h
    }
}

/// Packs packets into Ogg pages (at most 255 lacing values each; long packets continue on the next page).
struct OggPageWriter {
    let serial: UInt32
    private let emit: (Data) throws -> Void
    private var sequence: UInt32 = 0
    private var lacing: [UInt8] = []
    private var body = Data()
    /// The page starts with the rest of a packet from the previous page.
    private var continued = false
    /// Granule of the last packet completed on the current page (-1 when none).
    private var granule: Int64 = -1
    private var bosPending = false

    init(serial: UInt32, emit: @escaping (Data) throws -> Void) {
        self.serial = serial
        self.emit = emit
    }

    mutating func add(_ packet: Data, granule packetGranule: Int64) throws {
        var values: [UInt8] = Array(repeating: 255, count: packet.count / 255)
        values.append(UInt8(packet.count % 255))
        var offset = packet.startIndex
        var v = 0
        while v < values.count {
            if lacing.count == 255 {
                try writePage(eos: false)
                continued = v > 0
            }
            let take = min(255 - lacing.count, values.count - v)
            for k in 0..<take {
                let n = Int(values[v + k])
                lacing.append(values[v + k])
                body.append(packet[offset..<(offset + n)])
                offset += n
            }
            v += take
        }
        granule = packetGranule
    }

    /// Ends the current page (if anything is on it, or to carry the EOS flag).
    mutating func flush(bos: Bool = false, eos: Bool = false) throws {
        if bos { bosPending = true }
        guard !lacing.isEmpty || eos else { return }
        try writePage(eos: eos)
        continued = false
    }

    private mutating func writePage(eos: Bool) throws {
        var d = Data("OggS".utf8)
        d.append(0)
        d.append((continued ? 0x01 : 0) | (bosPending ? 0x02 : 0) | (eos ? 0x04 : 0))
        withUnsafeBytes(of: granule.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: serial.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.littleEndian) { d.append(contentsOf: $0) }
        d.append(contentsOf: [0, 0, 0, 0])
        d.append(UInt8(lacing.count))
        d.append(contentsOf: lacing)
        d.append(body)
        let crc = OggCRC.checksum(d)
        withUnsafeBytes(of: crc.littleEndian) { d.replaceSubrange(22..<26, with: $0) }
        try emit(d)
        sequence += 1
        lacing.removeAll(keepingCapacity: true)
        body.removeAll(keepingCapacity: true)
        granule = -1
        bosPending = false
    }
}

/// Ogg's CRC-32 (polynomial 0x04C11DB7, no reflection, zero initial value).
enum OggCRC {
    static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i) << 24
        for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? c << 1 ^ 0x04C1_1DB7 : c << 1 }
        return c
    }

    static func checksum(_ d: Data) -> UInt32 {
        var crc: UInt32 = 0
        d.withUnsafeBytes { raw in
            for b in raw { crc = crc << 8 ^ table[Int(crc >> 24 ^ UInt32(b))] }
        }
        return crc
    }
}
