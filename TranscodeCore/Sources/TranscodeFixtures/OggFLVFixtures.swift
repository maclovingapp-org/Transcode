import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import TranscodeCore

/// Ogg test files: Opus and FLAC encoded with AudioToolbox, plus a Theora header for the refusal path.
public enum OggFixture {
    public enum Codec: Sendable { case opus, flac, theora }

    public static func make(_ codec: Codec, from source: URL, to url: URL) async throws {
        let serial: UInt32 = 0x5452_4E53
        var pages = Data()
        var seq: UInt32 = 0
        func page(_ packets: [Data], granule: Int64, bos: Bool = false, eos: Bool = false) {
            pages.append(oggPage(serial: serial, sequence: seq, granule: granule, bos: bos, eos: eos, packets: packets))
            seq += 1
        }
        switch codec {
        case .theora:
            var id = Data([0x80]) + Data("theora".utf8)
            id.append(Data(count: 35))
            page([id], granule: 0, bos: true)
            page([Data([0x81]) + Data("theora".utf8) + Data(count: 8)], granule: 0)
            page([Data([0x82]) + Data("theora".utf8) + Data(count: 8)], granule: 0, eos: true)
        case .opus:
            let asset = AVURLAsset(url: source)
            let track = try require(try await asset.loadTracks(withMediaType: .audio).first)
            let (head, packets) = try await MatroskaFixture.opusPackets(asset, track)
            page([head], granule: 0, bos: true)
            page([Data("OpusTags".utf8) + vorbisComment(["TITLE=Ogg fixture"])], granule: 0)
            var granule = Int64(0)
            var batch: [Data] = []
            for (i, p) in packets.enumerated() {
                batch.append(p.data)
                granule += Int64(ForeignCodecsProbe.opusSamples(p.data))
                if batch.count == 10 || i == packets.count - 1 {
                    page(batch, granule: granule, eos: i == packets.count - 1)
                    batch = []
                }
            }
        case .flac:
            let (streamInfo, frames, rate) = try await flacFrames(source)
            var id = Data([0x7F]) + Data("FLAC".utf8) + Data([1, 0, 0, 0]) + Data("fLaC".utf8)
            id.append(streamInfo)
            page([id], granule: 0, bos: true)
            var granule = Int64(0)
            var batch: [Data] = []
            for (i, f) in frames.enumerated() {
                batch.append(f.data)
                granule += Int64(f.samples)
                if batch.count == 4 || i == frames.count - 1 {
                    page(batch, granule: granule, eos: i == frames.count - 1)
                    batch = []
                }
            }
            _ = rate
        }
        try pages.write(to: url, options: .atomic)
    }

    static func vorbisComment(_ entries: [String]) -> Data {
        func le32(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)]) }
        let vendor = Data("TranscodeFixtures".utf8)
        var d = le32(vendor.count) + vendor + le32(entries.count)
        for e in entries { d += le32(e.utf8.count) + Data(e.utf8) }
        return d
    }

    static func oggPage(serial: UInt32, sequence: UInt32, granule: Int64, bos: Bool, eos: Bool, packets: [Data]) -> Data {
        var lacing: [UInt8] = []
        for p in packets {
            var n = p.count
            while n >= 255 { lacing.append(255); n -= 255 }
            lacing.append(UInt8(n))
        }
        var d = Data("OggS".utf8)
        d.append(0)
        d.append((bos ? 0x02 : 0) | (eos ? 0x04 : 0))
        withUnsafeBytes(of: granule.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: serial.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.littleEndian) { d.append(contentsOf: $0) }
        d.append(contentsOf: [0, 0, 0, 0])
        d.append(UInt8(lacing.count))
        d.append(contentsOf: lacing)
        packets.forEach { d.append($0) }
        let crc = oggCRC(d)
        withUnsafeBytes(of: crc.littleEndian) { d.replaceSubrange(22..<26, with: $0) }
        return d
    }

    static func oggCRC(_ d: Data) -> UInt32 {
        var crc: UInt32 = 0
        for b in d {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }

    /// FLAC frames from AudioToolbox's encoder, and the STREAMINFO metadata block (with its 4-byte header).
    static func flacFrames(_ source: URL) async throws -> (Data, [(data: Data, samples: Int)], Double) {
        let asset = AVURLAsset(url: source)
        let track = try require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        reader.startReading()
        var pcm = Data()
        while let s = out.copyNextSampleBuffer(), let b = CMSampleBufferGetDataBuffer(s) {
            let n = CMBlockBufferGetDataLength(b)
            var chunk = Data(count: n)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }
            pcm.append(chunk)
        }
        var inFmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var outFmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatFLAC, mFormatFlags: 1, mBytesPerPacket: 0,
                                                 mFramesPerPacket: 4096, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inFmt, &outFmt, &conv) == noErr, let conv else { throw TranscodeError.invalidSettings("no FLAC encoder") }
        defer { AudioConverterDispose(conv) }
        let feed = PCMFeed(pcm, bytesPerFrame: 4)
        var frames: [(Data, Int)] = []
        let cap = 1 << 16
        let buf = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16)
        defer { buf.deallocate() }
        while true {
            var count: UInt32 = 1
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(cap), mData: buf))
            var desc = AudioStreamPacketDescription()
            let st = AudioConverterFillComplexBuffer(conv, PCMFeed.provide, Unmanaged.passUnretained(feed).toOpaque(), &count, &abl, &desc)
            guard st == noErr, count > 0 else { break }
            let frame = Data(bytes: buf, count: Int(desc.mDataByteSize))
            frames.append((frame, desc.mVariableFramesInPacket > 0 ? Int(desc.mVariableFramesInPacket) : 4096))
        }
        var size: UInt32 = 0
        AudioConverterGetPropertyInfo(conv, kAudioConverterCompressionMagicCookie, &size, nil)
        var cookie = Data(count: Int(size))
        cookie.withUnsafeMutableBytes { _ = AudioConverterGetProperty(conv, kAudioConverterCompressionMagicCookie, &size, $0.baseAddress!) }
        // Find the STREAMINFO block (type 0, length 34) wherever the cookie wraps it.
        var streamInfo = Data()
        for i in 0..<max(0, cookie.count - 37) where cookie[i] & 0x7F == 0 && cookie[i + 1] == 0 && cookie[i + 2] == 0 && cookie[i + 3] == 34 {
            streamInfo = Data([0x80, 0, 0, 34]) + cookie.subdata(in: (i + 4)..<(i + 38))
            break
        }
        return (streamInfo, frames.map { (data: $0.0, samples: $0.1) }, 48000)
    }
}

/// FLV test files from an existing movie: H.264 + AAC (with B-frames), synthesized MP3, or Sorenson (refused).
public enum FLVFixture {
    public enum Audio: Sendable { case aac, mp3, none }

    public static func make(from source: URL, to url: URL, audio: Audio = .aac, sorenson: Bool = false) async throws {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        var tags: [(order: Double, type: UInt8, ts: Int, body: Data)] = []
        var file = Data("FLV".utf8) + Data([1, audio == .none ? 0x01 : 0x05, 0, 0, 0, 9, 0, 0, 0, 0])

        var meta = Data([0x02, 0x00, 0x0A]) + Data("onMetaData".utf8) + Data([0x08, 0, 0, 0, 2])
        func number(_ key: String, _ v: Double) {
            meta += Data([0, UInt8(key.utf8.count)]) + Data(key.utf8) + Data([0x00])
            withUnsafeBytes(of: v.bitPattern.bigEndian) { meta.append(contentsOf: $0) }
        }
        number("duration", duration)
        number("framerate", 30)
        meta += Data([0, 0, 9])
        tags.append((-2, 18, 0, meta))

        if let v = try await asset.loadTracks(withMediaType: .video).first, let fd = try await v.load(.formatDescriptions).first {
            if sorenson {
                for i in 0..<30 { tags.append((Double(i) / 30, 9, i * 33, Data([i == 0 ? 0x12 : 0x22]) + Data(count: 64))) }
            } else {
                let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Data]
                let avcC = try require(atoms?["avcC"])
                tags.append((-1, 9, 0, Data([0x17, 0, 0, 0, 0]) + avcC))
                for s in try MatroskaFixture.readSamples(asset, v) {
                    let dts = s.dts.isNaN ? s.pts : s.dts
                    let cts = Int(((s.pts - dts) * 1000).rounded())
                    var body = Data([s.key ? 0x17 : 0x27, 1])
                    let c = UInt32(bitPattern: Int32(cts)) & 0xFF_FFFF
                    body.append(contentsOf: [UInt8(c >> 16), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF)])
                    body.append(s.data)
                    tags.append((dts, 9, Int((dts * 1000).rounded()), body))
                }
            }
        }
        switch audio {
        case .aac:
            if let a = try await asset.loadTracks(withMediaType: .audio).first, let fd = try await a.load(.formatDescriptions).first {
                var n = 0
                let cookie = CMAudioFormatDescriptionGetMagicCookie(fd, sizeOut: &n).map { Data(bytes: $0, count: n) }
                let asc = try require(cookie.flatMap(MatroskaFixture.audioSpecificConfig))
                tags.append((-1, 8, 0, Data([0xAF, 0]) + asc))
                for s in try MatroskaFixture.readSamples(asset, a) { tags.append((s.pts, 8, Int((max(0, s.pts) * 1000).rounded()), Data([0xAF, 1]) + s.data)) }
            }
        case .mp3:
            // Silent MPEG-1 Layer III frames, 128 kb/s, 44.1 kHz: 417 bytes, 1152 samples each; two per tag.
            let frame = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(count: 413)
            let perTag = 2
            let tagsNeeded = Int((duration * 44100 / 1152 / Double(perTag)).rounded(.up))
            for i in 0..<tagsNeeded {
                let t = Double(i * perTag * 1152) / 44100
                tags.append((t, 8, Int((t * 1000).rounded()), Data([0x2F]) + frame + frame))
            }
        case .none: break
        }

        tags.sort { $0.order < $1.order }
        for t in tags {
            var h = Data([t.type])
            h.append(contentsOf: [UInt8(t.body.count >> 16 & 0xFF), UInt8(t.body.count >> 8 & 0xFF), UInt8(t.body.count & 0xFF)])
            let ts = UInt32(max(0, t.ts))
            h.append(contentsOf: [UInt8(ts >> 16 & 0xFF), UInt8(ts >> 8 & 0xFF), UInt8(ts & 0xFF), UInt8(ts >> 24 & 0xFF), 0, 0, 0])
            file += h + t.body
            let total = UInt32(11 + t.body.count)
            file.append(contentsOf: [UInt8(total >> 24), UInt8(total >> 16 & 0xFF), UInt8(total >> 8 & 0xFF), UInt8(total & 0xFF)])
        }
        try file.write(to: url, options: .atomic)
    }
}

/// Feeds interleaved PCM to an AudioConverter.
final class PCMFeed {
    let pcm: Data
    let bytesPerFrame: Int
    var offset = 0
    var hold: UnsafeMutableRawPointer?

    init(_ pcm: Data, bytesPerFrame: Int) {
        self.pcm = pcm
        self.bytesPerFrame = bytesPerFrame
    }

    deinit { hold?.deallocate() }

    static let provide: AudioConverterComplexInputDataProc = { _, ioCount, ioData, _, user in
        let feed = Unmanaged<PCMFeed>.fromOpaque(user!).takeUnretainedValue()
        let remaining = feed.pcm.count - feed.offset
        guard remaining > 0 else { ioCount.pointee = 0; return noErr }
        let bytes = min(remaining, Int(ioCount.pointee) * feed.bytesPerFrame)
        feed.hold?.deallocate()
        let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        feed.pcm.withUnsafeBytes { p.copyMemory(from: $0.baseAddress! + feed.offset, byteCount: bytes) }
        feed.hold = p
        feed.offset += bytes
        ioCount.pointee = UInt32(bytes / feed.bytesPerFrame)
        ioData.pointee.mBuffers.mData = p
        ioData.pointee.mBuffers.mDataByteSize = UInt32(bytes)
        return noErr
    }
}

/// Opus TOC → samples, duplicated here because the fixture module only sees TranscodeCore's public API.
enum ForeignCodecsProbe {
    static func opusSamples(_ packet: Data) -> Int {
        guard let toc = packet.first else { return 0 }
        let config = Int(toc >> 3)
        let frameSize: Int = switch config {
        case 0...11: [480, 960, 1920, 2880][config % 4]
        case 12...15: [480, 960][config % 2]
        default: [120, 240, 480, 960][config % 4]
        }
        let frames: Int = switch toc & 3 {
        case 0: 1
        case 1, 2: 2
        default: packet.count > 1 ? Int(packet[packet.startIndex + 1] & 0x3F) : 0
        }
        return frameSize * frames
    }
}

private func require<T>(_ v: T?) throws -> T {
    guard let v else { throw TranscodeError.invalidSettings("fixture input missing") }
    return v
}
