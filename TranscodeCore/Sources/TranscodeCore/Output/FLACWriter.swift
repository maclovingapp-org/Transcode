import AudioToolbox
import Foundation

extension ContainerRewriter {
    /// Native FLAC (`fLaC` + STREAMINFO, VORBIS_COMMENT, PICTURE, frames) from a CAF holding FLAC packets, as
    /// AVAssetWriter writes them with `kAudioFormatFLAC`.
    public static func writeFLAC(fromCAF source: URL, to url: URL, metadata: RewrapMetadata) throws {
        let reader = try CAFPacketReader(url: source, expecting: kAudioFormatFLAC, name: "FLAC")
        guard var streamInfo = FLACMetadata.streamInfo(fromCookie: reader.cookie) else {
            throw TranscodeError.readerFailed("the FLAC audio has no stream description")
        }
        // Frame sizes and the length are filled in once the frames are written; MD5 zero means "not computed".
        FLACMetadata.setFrameSizes(&streamInfo, min: 0, max: 0)
        streamInfo.replaceSubrange(18..<34, with: Data(count: 16))

        var blocks: [(type: UInt8, body: Data)] = [(0, streamInfo), (4, vorbisComment(metadata.vorbisEntries))]
        if let art = metadata.artwork, !art.isEmpty {
            let picture = pictureBlock(art, mime: metadata.artworkMIMEType)
            if picture.count < 1 << 24 { blocks.append((6, picture)) }
        }

        let out = try OutputFile(url: url)
        try out.write(Data("fLaC".utf8))
        var streamInfoOffset: Int64 = 0
        for (i, b) in blocks.enumerated() {
            let last: UInt8 = i == blocks.count - 1 ? 0x80 : 0
            let n = b.body.count
            try out.write(Data([last | b.type, UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]))
            if b.type == 0 { streamInfoOffset = out.position }
            try out.write(b.body)
        }

        let fixedBlock = Int(streamInfo[0]) << 8 | Int(streamInfo[1])
        var total: Int64 = 0
        var minFrame = Int.max
        var maxFrame = 0
        try reader.forEachPacket(control: nil) { packet, frames in
            guard !packet.isEmpty else { return }
            total += Int64(FLACFrame.blockSize(packet) ?? (frames > 0 ? frames : fixedBlock))
            minFrame = min(minFrame, packet.count)
            maxFrame = max(maxFrame, packet.count)
            try out.write(packet)
        }
        FLACMetadata.setFrameSizes(&streamInfo, min: minFrame == .max ? 0 : minFrame, max: maxFrame)
        FLACMetadata.setTotalSamples(&streamInfo, total)
        try out.patch(at: streamInfoOffset, streamInfo)
        try out.close()
    }
}

/// FLAC metadata helpers.
enum FLACMetadata {
    /// The 34-byte STREAMINFO body from an AudioToolbox FLAC cookie (MP4 `dfLa` box), a `fLaC` header or bare blocks.
    static func streamInfo(fromCookie cookie: Data) -> Data? {
        guard let blocks = metadataBlocks(cookie) else { return nil }
        return blocks.first { $0.type == 0 && $0.body.count == 34 }?.body
    }

    /// Metadata blocks (type, body) in a FLAC cookie.
    static func metadataBlocks(_ cookie: Data) -> [(type: UInt8, body: Data)]? {
        var d = Data(cookie)
        if d.count >= 12, d[4..<8].elementsEqual("dfLa".utf8) { d = Data(d.dropFirst(12)) }
        if d.starts(with: Array("fLaC".utf8)) { d = Data(d.dropFirst(4)) }
        var out: [(UInt8, Data)] = []
        var i = 0
        while i + 4 <= d.count {
            let type = d[i] & 0x7F
            let last = d[i] & 0x80 != 0
            let n = Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
            guard i + 4 + n <= d.count else { break }
            out.append((type, d.subdata(in: (i + 4)..<(i + 4 + n))))
            i += 4 + n
            if last { break }
        }
        return out.isEmpty ? nil : out
    }

    static func setFrameSizes(_ si: inout Data, min: Int, max: Int) {
        for (offset, v) in [(4, min), (7, max)] {
            si[offset] = UInt8(v >> 16 & 0xFF)
            si[offset + 1] = UInt8(v >> 8 & 0xFF)
            si[offset + 2] = UInt8(v & 0xFF)
        }
    }

    /// 36-bit total samples: low 4 bits of byte 13, then bytes 14–17.
    static func setTotalSamples(_ si: inout Data, _ total: Int64) {
        let t = UInt64(max(0, min(total, (1 << 36) - 1)))
        si[13] = si[13] & 0xF0 | UInt8(t >> 32 & 0x0F)
        si[14] = UInt8(t >> 24 & 0xFF)
        si[15] = UInt8(t >> 16 & 0xFF)
        si[16] = UInt8(t >> 8 & 0xFF)
        si[17] = UInt8(t & 0xFF)
    }

    static func sampleRate(_ si: Data) -> Int { Int(si[10]) << 12 | Int(si[11]) << 4 | Int(si[12]) >> 4 }
    static func channels(_ si: Data) -> Int { Int(si[12] >> 1 & 0x07) + 1 }
    static func bitsPerSample(_ si: Data) -> Int { (Int(si[12] & 1) << 4 | Int(si[13] >> 4)) + 1 }
}
