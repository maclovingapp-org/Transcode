import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import TranscodeCore

/// Writes Matroska/WebM test files from an existing movie by copying its compressed samples, so tests cover the
/// MKV reader without any binary fixtures in git. Options exercise the container features real files use.
public enum MatroskaFixture {
    public enum Lacing: Sendable { case none, xiph, ebml, fixed }

    public struct Options: Sendable {
        public var webm = false
        /// Unknown-size Segment and Clusters, as browsers' MediaRecorder writes them.
        public var unknownSizes = false
        /// Audio packets per laced block (1 = no lacing).
        public var lacing: Lacing = .none
        public var framesPerLace = 4
        /// Leaves out sound after this time, in seconds.
        public var audioUntil: Double?
        /// Video frames in BlockGroups (with ReferenceBlock on non-keyframes) instead of SimpleBlocks.
        public var blockGroups = false
        /// Re-encode the audio to Opus (decoded back to PCM by the reader).
        public var opus = false
        /// Write the audio track with this codec ID instead (to exercise unsupported codecs).
        public var audioCodecID: String?
        public var videoCodecID: String?
        public var chapters: [(title: String, start: Double)] = []
        public var subtitles: [(start: Double, end: Double, text: String)] = []
        /// Subtitle codec ID: "S_TEXT/UTF8" or "S_TEXT/ASS".
        public var subtitleCodec = "S_TEXT/UTF8"
        public var title: String?
        /// Cut the file off at this fraction of its size (a download that never finished).
        public var truncate: Double?

        public init() {}
    }

    struct Frame {
        var track: Int
        var pts: Double // seconds
        var order: Double // interleave key: decode time for video, presentation time otherwise
        var key: Bool
        var data: Data
        var duration: Double?
        /// Extra frames laced into the same block.
        var laced: [Data] = []
    }

    public static func make(from source: URL, to url: URL, options: Options = Options()) async throws {
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.load(.tracks)
        var entries: [Data] = []
        var frames: [Frame] = []
        var number = 0
        let duration = try await asset.load(.duration).seconds

        if let v = tracks.first(where: { $0.mediaType == .video }), let fd = try await v.load(.formatDescriptions).first {
            number += 1
            let dims = CMVideoFormatDescriptionGetDimensions(fd)
            let fps = Double(try await v.load(.nominalFrameRate))
            let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Data]
            let codec = CMFormatDescriptionGetMediaSubType(fd)
            let (id, priv): (String, Data?) = switch codec {
            case kCMVideoCodecType_H264: ("V_MPEG4/ISO/AVC", atoms?["avcC"])
            case kCMVideoCodecType_HEVC: ("V_MPEGH/ISO/HEVC", atoms?["hvcC"])
            default: ("V_UNKNOWN", nil)
            }
            var video = EBML.uint(0xB0, UInt64(dims.width)) + EBML.uint(0xBA, UInt64(dims.height))
            video += EBML.element(0x55B0, EBML.uint(0x55BB, 1) + EBML.uint(0x55BA, 1) + EBML.uint(0x55B1, 1))
            var entry = EBML.uint(0xD7, UInt64(number)) + EBML.uint(0x73C5, UInt64(number)) + EBML.uint(0x83, 1)
            entry += EBML.string(0x86, options.videoCodecID ?? id) + EBML.uint(0x9C, 0) + EBML.string(0x22B59C, "und")
            if fps > 0 { entry += EBML.uint(0x23E383, UInt64((1e9 / fps).rounded())) }
            if let priv { entry += EBML.element(0x63A2, priv) }
            entry += EBML.element(0xE0, video)
            entries.append(EBML.element(0xAE, entry))
            let track = number
            for s in try readSamples(asset, v) {
                frames.append(Frame(track: track, pts: s.pts, order: s.dts.isNaN ? s.pts : s.dts, key: s.key, data: s.data, duration: nil))
            }
        }

        if let a = tracks.first(where: { $0.mediaType == .audio }), let fd = try await a.load(.formatDescriptions).first {
            number += 1
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)!.pointee
            let track = number
            var entry = EBML.uint(0xD7, UInt64(track)) + EBML.uint(0x73C5, UInt64(track)) + EBML.uint(0x83, 2)
            entry += EBML.string(0x22B59C, "eng")
            if options.opus {
                let (head, packets) = try await opusPackets(asset, a)
                entry += EBML.string(0x86, "A_OPUS") + EBML.element(0x63A2, head)
                let preSkip = Int(head[10]) | Int(head[11]) << 8
                entry += EBML.uint(0x56AA, UInt64(Double(preSkip) / 48000 * 1e9)) + EBML.uint(0x56BB, 80_000_000)
                entry += EBML.element(0xE1, EBML.float(0xB5, 48000) + EBML.uint(0x9F, 2))
                for p in packets { frames.append(Frame(track: track, pts: p.pts, order: p.pts, key: true, data: p.data, duration: nil)) }
            } else {
                var cookieSize = 0
                let cookie = CMAudioFormatDescriptionGetMagicCookie(fd, sizeOut: &cookieSize).map { Data(bytes: $0, count: cookieSize) }
                entry += EBML.string(0x86, options.audioCodecID ?? "A_AAC")
                if let asc = cookie.flatMap(audioSpecificConfig) { entry += EBML.element(0x63A2, asc) }
                entry += EBML.uint(0x23E383, UInt64(1024 / asbd.mSampleRate * 1e9))
                entry += EBML.element(0xE1, EBML.float(0xB5, asbd.mSampleRate) + EBML.uint(0x9F, UInt64(asbd.mChannelsPerFrame)))
                for s in try readSamples(asset, a) { frames.append(Frame(track: track, pts: s.pts, order: s.pts, key: true, data: s.data, duration: nil)) }
            }
            entries.append(EBML.element(0xAE, entry))
        }

        if !options.subtitles.isEmpty {
            number += 1
            let track = number
            var entry = EBML.uint(0xD7, UInt64(track)) + EBML.uint(0x73C5, UInt64(track)) + EBML.uint(0x83, 17)
            entry += EBML.string(0x86, options.subtitleCodec) + EBML.string(0x22B59C, "fre")
            entries.append(EBML.element(0xAE, entry))
            for (i, s) in options.subtitles.enumerated() {
                let text = options.subtitleCodec == "S_TEXT/ASS" ? "\(i),0,Default,,0,0,0,,{\\i1}\(s.text){\\i0}" : "<i>\(s.text)</i>"
                frames.append(Frame(track: track, pts: s.start, order: s.start, key: true, data: Data(text.utf8), duration: s.end - s.start))
            }
        }

        if let end = options.audioUntil { frames.removeAll { $0.track == 2 && $0.order > end } }
        // Lace consecutive audio packets together.
        if options.lacing != .none, !options.opus, let audioTrack = entries.count > 1 ? 2 : nil {
            let audio = frames.filter { $0.track == audioTrack }
            frames.removeAll { $0.track == audioTrack }
            var k = 0
            while k < audio.count {
                var f = audio[k]
                let n = min(options.framesPerLace, audio.count - k)
                f.laced = audio[(k + 1)..<(k + n)].map(\.data)
                frames.append(f)
                k += n
            }
        }
        // Interleave in file order and group into ~1 s clusters.
        frames.sort { $0.order < $1.order }
        var clusters = Data()
        var i = 0
        while i < frames.count {
            let clusterStart = max(0, frames[i].order)
            let clusterTC = Int64((clusterStart * 1000).rounded(.down))
            var body = EBML.uint(0xE7, UInt64(clusterTC))
            while i < frames.count, frames[i].order < clusterStart + 1 {
                let f = frames[i]
                if !f.laced.isEmpty {
                    body += EBML.element(0xA3, block(track: f.track, rel: Int64((f.pts * 1000).rounded()) - clusterTC, flags: 0x80,
                                                    frames: [f.data] + f.laced, lacing: options.lacing))
                    i += 1
                    continue
                }
                let rel = Int64((f.pts * 1000).rounded()) - clusterTC
                if let dur = f.duration {
                    body += EBML.element(0xA0, EBML.element(0xA1, block(track: f.track, rel: rel, flags: 0, frames: [f.data], lacing: .none))
                                         + EBML.uint(0x9B, UInt64((dur * 1000).rounded())))
                } else if options.blockGroups, f.track == 1 {
                    var group = EBML.element(0xA1, block(track: f.track, rel: rel, flags: 0, frames: [f.data], lacing: .none))
                    if !f.key { group += EBML.sint(0xFB, -33) }
                    body += EBML.element(0xA0, group)
                } else {
                    body += EBML.element(0xA3, block(track: f.track, rel: rel, flags: f.key ? 0x80 : 0, frames: [f.data], lacing: .none))
                }
                i += 1
            }
            clusters += options.unknownSizes ? EBML.unknownSize(0x1F43B675) + body : EBML.element(0x1F43B675, body)
        }

        var info = EBML.uint(0x2AD7B1, 1_000_000) + EBML.string(0x4D80, "TranscodeFixtures") + EBML.string(0x5741, "TranscodeFixtures")
        if !options.unknownSizes { info += EBML.float(0x4489, duration * 1000) }
        if let title = options.title { info += EBML.string(0x7BA9, title) }
        var segment = EBML.element(0x1549A966, info) + EBML.element(0x1654AE6B, entries.reduce(Data(), +))
        if !options.chapters.isEmpty {
            var edition = EBML.uint(0x45DB, 1)
            for (n, c) in options.chapters.enumerated() {
                edition += EBML.element(0xB6, EBML.uint(0x73C4, UInt64(n + 1)) + EBML.uint(0x91, UInt64(c.start * 1e9))
                                        + EBML.element(0x80, EBML.string(0x85, c.title) + EBML.string(0x437C, "eng")))
            }
            segment += EBML.element(0x1043A770, EBML.element(0x45B9, edition))
        }
        segment += clusters

        let docType = options.webm ? "webm" : "matroska"
        var file = EBML.element(0x1A45DFA3, EBML.uint(0x4286, 1) + EBML.uint(0x42F7, 1) + EBML.uint(0x42F2, 4) + EBML.uint(0x42F3, 8)
                                + EBML.string(0x4282, docType) + EBML.uint(0x4287, 4) + EBML.uint(0x4285, 2))
        file += options.unknownSizes ? EBML.unknownSize(0x18538067) + segment : EBML.element(0x18538067, segment)
        if let t = options.truncate { file = file.prefix(Int(Double(file.count) * t)) }
        try file.write(to: url, options: .atomic)
    }

    // MARK: - Blocks

    static func block(track: Int, rel: Int64, flags: UInt8, frames: [Data], lacing: Lacing) -> Data {
        var d = EBML.vint(UInt64(track))
        let tc = UInt16(bitPattern: Int16(clamping: rel))
        d.append(contentsOf: [UInt8(tc >> 8), UInt8(tc & 0xFF)])
        guard frames.count > 1, lacing != .none else {
            d.append(flags)
            frames.forEach { d.append($0) }
            return d
        }
        var mode = lacing
        if mode == .fixed, Set(frames.map(\.count)).count != 1 { mode = .xiph } // fixed lacing needs equal sizes
        let bits: UInt8 = switch mode {
        case .xiph: 0x02
        case .fixed: 0x04
        case .ebml: 0x06
        case .none: 0
        }
        d.append(flags | bits)
        d.append(UInt8(frames.count - 1))
        switch mode {
        case .xiph:
            for f in frames.dropLast() {
                var n = f.count
                while n >= 255 { d.append(255); n -= 255 }
                d.append(UInt8(n))
            }
        case .ebml:
            d += EBML.vint(UInt64(frames[0].count))
            for k in 1..<(frames.count - 1) {
                let delta = Int64(frames[k].count) - Int64(frames[k - 1].count)
                d += EBML.svint(delta)
            }
        default: break
        }
        frames.forEach { d.append($0) }
        return d
    }

    // MARK: - Samples

    struct Sample {
        var pts: Double
        var dts: Double
        var key: Bool
        var data: Data
    }

    static func readSamples(_ asset: AVAsset, _ track: AVAssetTrack) throws -> [Sample] {
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        out.alwaysCopiesSampleData = false
        reader.add(out)
        reader.startReading()
        var samples: [Sample] = []
        while let s = out.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(s)
            guard n > 0, let block = CMSampleBufferGetDataBuffer(s) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr)
            var all = Data(count: length)
            all.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            let pts = CMSampleBufferGetPresentationTimeStamp(s).seconds
            let dts = CMSampleBufferGetDecodeTimeStamp(s).seconds
            if track.mediaType == .audio {
                var descs: UnsafePointer<AudioStreamPacketDescription>?
                var count = 0
                CMSampleBufferGetAudioStreamPacketDescriptionsPtr(s, packetDescriptionsPointerOut: &descs, sizeOut: &count)
                let packets = count / MemoryLayout<AudioStreamPacketDescription>.size
                let fpp = CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(s)!)!.pointee
                for k in 0..<packets {
                    let d = descs![k]
                    let t = pts + Double(k) * Double(fpp.mFramesPerPacket) / fpp.mSampleRate
                    samples.append(Sample(pts: t, dts: t, key: true, data: all.subdata(in: Int(d.mStartOffset)..<Int(d.mStartOffset) + Int(d.mDataByteSize))))
                }
            } else {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]]
                let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
                samples.append(Sample(pts: pts, dts: dts, key: !notSync, data: all))
            }
        }
        return samples
    }

    /// ES_Descriptor (AAC magic cookie) → AudioSpecificConfig (DecoderSpecificInfo, tag 5).
    static func audioSpecificConfig(_ cookie: Data) -> Data? {
        var i = cookie.startIndex
        while i < cookie.endIndex {
            if cookie[i] == 0x05, i + 1 < cookie.endIndex {
                var j = i + 1
                var len = 0
                while j < cookie.endIndex {
                    len = len << 7 | Int(cookie[j] & 0x7F)
                    defer { j += 1 }
                    if cookie[j] & 0x80 == 0 { break }
                }
                if len > 0, len <= 8, j + len <= cookie.endIndex { return cookie.subdata(in: j..<(j + len)) }
            }
            i += 1
        }
        return nil
    }

    /// Decodes the source audio and re-encodes it as 20 ms Opus packets with AudioToolbox's encoder.
    static func opusPackets(_ asset: AVAsset, _ track: AVAssetTrack) async throws -> (head: Data, packets: [(pts: Double, data: Data)]) {
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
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
        var inFmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var outFmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                                 mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inFmt, &outFmt, &conv) == noErr, let conv else { throw TranscodeError.invalidSettings("no Opus encoder") }
        defer { AudioConverterDispose(conv) }
        var prime = AudioConverterPrimeInfo()
        var primeSize = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
        AudioConverterGetProperty(conv, kAudioConverterPrimeInfo, &primeSize, &prime)
        let preSkip = UInt16(prime.leadingFrames > 0 ? prime.leadingFrames : 312)

        final class Feed {
            var pcm: Data
            var offset = 0
            var hold: UnsafeMutableRawPointer?
            init(_ pcm: Data) { self.pcm = pcm }
        }
        let feed = Feed(pcm)
        var packets: [(Double, Data)] = []
        let outBytes = 4096
        let outBuf = UnsafeMutableRawPointer.allocate(byteCount: outBytes, alignment: 16)
        defer { outBuf.deallocate(); feed.hold?.deallocate() }
        var frame = 0.0
        while true {
            var count: UInt32 = 1
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outBytes), mData: outBuf))
            var desc = AudioStreamPacketDescription()
            let st = AudioConverterFillComplexBuffer(conv, { _, ioCount, ioData, _, user in
                let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                let remaining = feed.pcm.count - feed.offset
                guard remaining > 0 else { ioCount.pointee = 0; return noErr }
                let bytes = min(remaining, Int(ioCount.pointee) * 8)
                feed.hold?.deallocate()
                let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
                feed.pcm.withUnsafeBytes { p.copyMemory(from: $0.baseAddress! + feed.offset, byteCount: bytes) }
                feed.hold = p
                feed.offset += bytes
                ioCount.pointee = UInt32(bytes / 8)
                ioData.pointee.mBuffers.mData = p
                ioData.pointee.mBuffers.mDataByteSize = UInt32(bytes)
                return noErr
            }, Unmanaged.passUnretained(feed).toOpaque(), &count, &abl, &desc)
            guard st == noErr, count > 0 else { break }
            packets.append((frame / 48000, Data(bytes: outBuf, count: Int(desc.mDataByteSize))))
            frame += 960
        }
        var head = Data("OpusHead".utf8)
        head.append(contentsOf: [1, 2, UInt8(preSkip & 0xFF), UInt8(preSkip >> 8)])
        head.append(contentsOf: [0x80, 0xBB, 0, 0, 0, 0, 0]) // 48000 Hz, 0 dB gain, mapping family 0
        return (head, packets)
    }
}

/// Minimal EBML writer for fixtures.
enum EBML {
    static func id(_ v: UInt32) -> Data {
        var d = Data()
        var started = false
        for shift in stride(from: 24, through: 0, by: -8) {
            let b = UInt8(v >> UInt32(shift) & 0xFF)
            if b != 0 || started { d.append(b); started = true }
        }
        return d
    }

    static func vint(_ v: UInt64) -> Data {
        var len = 1
        while len < 8 && v >= (UInt64(1) << (7 * UInt64(len))) - 1 { len += 1 }
        var d = Data()
        for i in (0..<len).reversed() { d.append(UInt8(v >> (8 * UInt64(i)) & 0xFF)) }
        d[d.startIndex] |= UInt8(0x80 >> (len - 1))
        return d
    }

    /// Signed vint (EBML lacing deltas).
    static func svint(_ v: Int64) -> Data {
        var len = 1
        while len < 8 {
            let bias = (Int64(1) << (7 * len - 1)) - 1
            if v >= -bias && v <= bias { break }
            len += 1
        }
        let bias = (Int64(1) << (7 * len - 1)) - 1
        let raw = UInt64(v + bias)
        var d = Data()
        for i in (0..<len).reversed() { d.append(UInt8(raw >> (8 * UInt64(i)) & 0xFF)) }
        d[d.startIndex] |= UInt8(0x80 >> (len - 1))
        return d
    }

    static func element(_ id: UInt32, _ payload: Data) -> Data { Self.id(id) + vint(UInt64(payload.count)) + payload }
    static func unknownSize(_ id: UInt32) -> Data { Self.id(id) + Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) }

    static func uint(_ id: UInt32, _ v: UInt64) -> Data {
        var d = Data()
        var started = false
        for shift in stride(from: 56, through: 0, by: -8) {
            let b = UInt8(v >> UInt64(shift) & 0xFF)
            if b != 0 || started || shift == 0 { d.append(b); started = true }
        }
        return element(id, d)
    }

    static func sint(_ id: UInt32, _ v: Int64) -> Data {
        let bytes = withUnsafeBytes(of: v.bigEndian) { Data($0) }
        return element(id, bytes.suffix(2))
    }

    static func float(_ id: UInt32, _ v: Double) -> Data {
        element(id, withUnsafeBytes(of: v.bitPattern.bigEndian) { Data($0) })
    }

    static func string(_ id: UInt32, _ s: String) -> Data { element(id, Data(s.utf8)) }
}
