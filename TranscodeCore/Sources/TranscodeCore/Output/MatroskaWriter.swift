import AudioToolbox
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

extension ContainerRewriter {
    /// Matroska from a QuickTime / MPEG-4 movie, without re-encoding: every packet is copied as-is.
    ///
    /// Carries H.264, HEVC, AV1, VP9, ProRes and Motion JPEG video; AAC, Opus, FLAC, ALAC, AC-3, E-AC-3, MP3 and PCM
    /// audio; tx3g subtitles (as plain UTF-8 text); chapters, tags and cover art. AAC/Opus encoder priming becomes
    /// `CodecDelay` and end trimming `DiscardPadding`, so the audio keeps its exact length and sync. `progress` is
    /// called on a background thread.
    public static func writeMatroska(fromMovie source: URL, to url: URL, metadata: RewrapMetadata,
                                     control: JobControl? = nil, progress: ((Double) -> Void)? = nil) async throws {
        let plan = try await MatroskaPlan.load(source)
        let muxer = MatroskaMuxer(plan: plan, url: url, metadata: metadata, control: control, progress: progress)
        let cancelled = CancelFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try muxer.run { cancelled.value }
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.value = true
        }
    }
}

// MARK: - Plan

/// What goes into the file, gathered with AVFoundation's async loading before muxing starts.
struct MatroskaPlan: @unchecked Sendable {
    enum Kind { case video, audio, subtitle }

    struct Track {
        let track: AVAssetTrack
        let kind: Kind
        let codecID: String
        var codecPrivate: Data?
        /// Children of the Video / Audio element.
        var settings: [Data]
        let language: String
        let enabled: Bool
        /// Movie time = media time + offset (the track's edit list).
        let offsetNs: Int64
        var defaultDurationNs: Int64?
        var asbd: AudioStreamBasicDescription?
        /// AAC and Opus carry encoder priming that players must skip (`CodecDelay`).
        var primed = false
    }

    let asset: AVURLAsset
    let durationNs: Int64
    var tracks: [Track]
    let chapters: [ChapterInfo]

    static func load(_ url: URL) async throws -> MatroskaPlan {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard (try? await asset.load(.isReadable)) == true else {
            throw TranscodeError.unsupported(UnsupportedReason(code: .unreadable, detail: "not a readable movie"))
        }
        let duration = try await asset.load(.duration)
        let all = try await asset.load(.tracks)
        var chapterTrackIDs: Set<CMPersistentTrackID> = []
        for t in all where t.mediaType == .video || t.mediaType == .audio {
            for c in (try? await t.loadAssociatedTracks(ofType: .chapterList)) ?? [] { chapterTrackIDs.insert(c.trackID) }
        }
        var tracks: [Track] = []
        for kind in [Kind.video, .audio, .subtitle] {
            let type: AVMediaType = switch kind {
            case .video: .video
            case .audio: .audio
            case .subtitle: .subtitle
            }
            for t in all where t.mediaType == type && !chapterTrackIDs.contains(t.trackID) {
                guard let fd = try await t.load(.formatDescriptions).first else { continue }
                if let track = try await describe(t, kind: kind, format: fd) { tracks.append(track) }
            }
        }
        guard !tracks.isEmpty else { throw TranscodeError.unsupported(UnsupportedReason(code: .noMediaTracks, detail: "")) }
        return MatroskaPlan(asset: asset, durationNs: nanoseconds(duration), tracks: tracks, chapters: await loadChapters(asset))
    }

    private static func describe(_ t: AVAssetTrack, kind: Kind, format fd: CMFormatDescription) async throws -> Track? {
        let code = (try? await t.load(.languageCode)) ?? nil
        let language = MatroskaLanguage.code(code)
        let enabled = (try? await t.load(.isEnabled)) ?? true
        let segments = (try? await t.load(.segments)) ?? []
        var offset: Int64 = 0
        if let s = segments.first(where: { !$0.isEmpty }) {
            offset = nanoseconds(s.timeMapping.target.start) - nanoseconds(s.timeMapping.source.start)
        }
        let subtype = CMFormatDescriptionGetMediaSubType(fd)
        func make(_ id: String, _ priv: Data?, _ settings: [Data]) -> Track {
            Track(track: t, kind: kind, codecID: id, codecPrivate: priv, settings: settings, language: language,
                  enabled: enabled, offsetNs: offset)
        }
        switch kind {
        case .video:
            guard let (id, priv) = videoCodec(subtype, fd) else {
                throw TranscodeError.invalidSettings("MKV can't hold \(fourCC(subtype)) video")
            }
            var track = make(id, priv, videoSettings(fd))
            // DefaultDuration only for constant frame rate (shortest frame ≈ average frame).
            let fps = Double(try await t.load(.nominalFrameRate))
            let minFrame = try await t.load(.minFrameDuration)
            if minFrame.isNumeric, minFrame.seconds > 0 {
                if fps <= 0 || abs(1 / minFrame.seconds - fps) / fps < 0.01 { track.defaultDurationNs = nanoseconds(minFrame) }
            } else if fps > 0 {
                track.defaultDurationNs = Int64((1e9 / fps).rounded())
            }
            return track
        case .audio:
            guard let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return nil }
            let asbd = asbdPtr.pointee
            var cookieSize = 0
            let cookie = CMAudioFormatDescriptionGetMagicCookie(fd, sizeOut: &cookieSize).map { Data(bytes: $0, count: cookieSize) }
            guard let (id, priv, bits) = audioCodec(asbd, cookie: cookie) else {
                throw TranscodeError.invalidSettings("MKV can't hold \(fourCC(asbd.mFormatID)) audio")
            }
            var settings: [Data] = []
            let he = asbd.mFormatID == kAudioFormatMPEG4AAC_HE || asbd.mFormatID == kAudioFormatMPEG4AAC_HE_V2
            settings.append(EBMLWriter.float(0xB5, he ? asbd.mSampleRate / 2 : asbd.mSampleRate))
            if he { settings.append(EBMLWriter.float(0x78B5, asbd.mSampleRate)) }
            settings.append(EBMLWriter.uint(0x9F, UInt64(max(1, asbd.mChannelsPerFrame))))
            if let bits { settings.append(EBMLWriter.uint(0x6264, UInt64(bits))) }
            var track = make(id, priv, settings)
            track.asbd = asbd
            track.primed = id == "A_AAC" || id == "A_OPUS"
            return track
        case .subtitle:
            guard subtype == kCMTextFormatType_3GText else { return nil }
            return make("S_TEXT/UTF8", nil, [])
        }
    }

    private static func loadChapters(_ asset: AVAsset) async -> [ChapterInfo] {
        let languages = Locale.preferredLanguages + ["en", "und"]
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages) else { return [] }
        var out: [ChapterInfo] = []
        for g in groups {
            var title = ""
            if let item = AVMetadataItem.metadataItems(from: g.items, filteredByIdentifier: .commonIdentifierTitle).first ?? g.items.first {
                title = (try? await item.load(.stringValue)) ?? ""
            }
            out.append(ChapterInfo(title: title.isEmpty ? "Chapter \(out.count + 1)" : title,
                                   start: g.timeRange.start.seconds, duration: g.timeRange.duration.seconds))
        }
        return out
    }

    // MARK: Codec mapping

    static func videoCodec(_ subtype: FourCharCode, _ fd: CMFormatDescription) -> (String, Data?)? {
        let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        func atom(_ name: String) -> Data? {
            if let d = atoms?[name] as? Data { return d }
            return (atoms?[name] as? [Data])?.first
        }
        switch fourCC(subtype) {
        case "avc1", "avc3": return atom("avcC").map { ("V_MPEG4/ISO/AVC", $0) }
        case "hvc1", "hev1", "dvh1", "dvhe": return atom("hvcC").map { ("V_MPEGH/ISO/HEVC", $0) }
        case "av01": return atom("av1C").map { ("V_AV1", $0) }
        case "vp09": return ("V_VP9", nil)
        case "apco", "apcs", "apcn", "apch", "ap4h", "ap4x":
            return ("V_PRORES", withUnsafeBytes(of: subtype.bigEndian) { Data($0) })
        case "jpeg": return ("V_MJPEG", nil)
        default: return nil
        }
    }

    static func audioCodec(_ asbd: AudioStreamBasicDescription, cookie: Data?) -> (String, Data?, Int?)? {
        switch asbd.mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD,
             kAudioFormatMPEG4AAC_ELD:
            let asc = cookie.flatMap(MatroskaCodecConfig.audioSpecificConfig)
                ?? ForeignCodecs.synthesizeASC(codecID: "A_AAC", rate: asbd.mSampleRate, channels: Int(asbd.mChannelsPerFrame))
            return ("A_AAC", asc, nil)
        case kAudioFormatOpus:
            // The real pre-skip is patched in once the first packets have been read.
            guard let head = OpusHeader.make(channels: Int(asbd.mChannelsPerFrame), preSkip: 312, inputRate: 48000, cookie: cookie)
            else { return nil }
            return ("A_OPUS", head, nil)
        case kAudioFormatFLAC:
            guard let si = cookie.flatMap(FLACMetadata.streamInfo(fromCookie:)) else { return nil }
            var info = si
            FLACMetadata.setFrameSizes(&info, min: 0, max: 0)
            info.replaceSubrange(18..<34, with: Data(count: 16))
            return ("A_FLAC", Data("fLaC".utf8) + Data([0x80, 0, 0, 34]) + info, FLACMetadata.bitsPerSample(info))
        case kAudioFormatAppleLossless:
            guard let config = cookie.flatMap(MatroskaCodecConfig.alacConfig) else { return nil }
            return ("A_ALAC", config, Int(config[12 + 5]))
        case kAudioFormatAC3: return ("A_AC3", nil, nil)
        case kAudioFormatEnhancedAC3: return ("A_EAC3", nil, nil)
        case kAudioFormatMPEGLayer3: return ("A_MPEG/L3", nil, nil)
        case kAudioFormatMPEGLayer2: return ("A_MPEG/L2", nil, nil)
        case kAudioFormatLinearPCM:
            let f = asbd.mFormatFlags
            guard f & kAudioFormatFlagIsNonInterleaved == 0 || asbd.mChannelsPerFrame == 1,
                  asbd.mBitsPerChannel % 8 == 0, asbd.mBytesPerFrame == asbd.mBitsPerChannel / 8 * asbd.mChannelsPerFrame
            else { return nil }
            let bits = Int(asbd.mBitsPerChannel)
            if f & kAudioFormatFlagIsFloat != 0 {
                return f & kAudioFormatFlagIsBigEndian == 0 ? ("A_PCM/FLOAT/IEEE", nil, bits) : nil
            }
            return (f & kAudioFormatFlagIsBigEndian != 0 ? "A_PCM/INT/BIG" : "A_PCM/INT/LIT", nil, bits)
        default:
            return nil
        }
    }

    static func videoSettings(_ fd: CMFormatDescription) -> [Data] {
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        var v = [EBMLWriter.uint(0xB0, UInt64(dims.width)), EBMLWriter.uint(0xBA, UInt64(dims.height))]
        func ext(_ key: CFString) -> Any? { CMFormatDescriptionGetExtension(fd, extensionKey: key) }
        if let par = ext(kCMFormatDescriptionExtension_PixelAspectRatio) as? [String: Any],
           let h = (par[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String] as? NSNumber)?.doubleValue,
           let vs = (par[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String] as? NSNumber)?.doubleValue,
           h > 0, vs > 0, h != vs {
            v.append(EBMLWriter.uint(0x54B0, UInt64((Double(dims.width) * h / vs).rounded())))
            v.append(EBMLWriter.uint(0x54BA, UInt64(dims.height)))
            v.append(EBMLWriter.uint(0x54B2, 0))
        }
        if let fields = (ext(kCMFormatDescriptionExtension_FieldCount) as? NSNumber)?.intValue {
            v.append(EBMLWriter.uint(0x9A, fields == 2 ? 1 : 2))
        }
        var colour: [Data] = []
        if let s = ext(kCMFormatDescriptionExtension_YCbCrMatrix) as? String {
            let m = CVYCbCrMatrixGetIntegerCodePointForString(s as CFString)
            if m > 0, m != 2 { colour.append(EBMLWriter.uint(0x55B1, UInt64(m))) }
        }
        if let bits = (ext(kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue, bits > 0 {
            colour.append(EBMLWriter.uint(0x55B2, UInt64(bits)))
        }
        if let full = (ext(kCMFormatDescriptionExtension_FullRangeVideo) as? NSNumber)?.boolValue {
            colour.append(EBMLWriter.uint(0x55B9, full ? 2 : 1))
        }
        if let s = ext(kCMFormatDescriptionExtension_TransferFunction) as? String {
            let t = CVTransferFunctionGetIntegerCodePointForString(s as CFString)
            if t > 0, t != 2 { colour.append(EBMLWriter.uint(0x55BA, UInt64(t))) }
        }
        if let s = ext(kCMFormatDescriptionExtension_ColorPrimaries) as? String {
            let p = CVColorPrimariesGetIntegerCodePointForString(s as CFString)
            if p > 0, p != 2 { colour.append(EBMLWriter.uint(0x55BB, UInt64(p))) }
        }
        if let cll = ext(kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data, cll.count >= 4 {
            let b = [UInt8](cll)
            colour.append(EBMLWriter.uint(0x55BC, UInt64(b[0]) << 8 | UInt64(b[1])))
            colour.append(EBMLWriter.uint(0x55BD, UInt64(b[2]) << 8 | UInt64(b[3])))
        }
        if let mdcv = ext(kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data, mdcv.count >= 24 {
            let b = [UInt8](mdcv)
            func u16(_ i: Int) -> Double { Double(UInt16(b[i]) << 8 | UInt16(b[i + 1])) }
            func u32(_ i: Int) -> Double { Double(UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])) }
            // SMPTE ST 2086 order: green, blue, red, white point (0.00002 units), then luminance (0.0001 cd/m²).
            let ids: [(UInt32, Double)] = [
                (0x55D1, u16(8) * 0.00002), (0x55D2, u16(10) * 0.00002), // red
                (0x55D3, u16(0) * 0.00002), (0x55D4, u16(2) * 0.00002), // green
                (0x55D5, u16(4) * 0.00002), (0x55D6, u16(6) * 0.00002), // blue
                (0x55D7, u16(12) * 0.00002), (0x55D8, u16(14) * 0.00002),
                (0x55D9, u32(16) * 0.0001), (0x55DA, u32(20) * 0.0001),
            ]
            colour.append(EBMLWriter.master(0x55D0, ids.map { EBMLWriter.float($0.0, $0.1) }))
        }
        if !colour.isEmpty { v.append(EBMLWriter.master(0x55B0, colour)) }
        return v
    }
}

enum MatroskaCodecConfig {
    /// AudioSpecificConfig (DecoderSpecificInfo, tag 5) from an MPEG-4 ES_Descriptor cookie.
    static func audioSpecificConfig(_ cookie: Data) -> Data? {
        let d = [UInt8](cookie)
        func length(_ i: inout Int) -> Int? {
            var n = 0
            for _ in 0..<4 {
                guard i < d.count else { return nil }
                let b = d[i]
                i += 1
                n = n << 7 | Int(b & 0x7F)
                if b & 0x80 == 0 { return n }
            }
            return n
        }
        var i = d.first == 0x03 ? 0 : (d.count > 4 && d[4] == 0x03 ? 4 : -1)
        if i >= 0 {
            // ES_Descriptor → DecoderConfigDescriptor → DecoderSpecificInfo.
            i += 1
            guard length(&i) != nil, i + 3 <= d.count else { return nil }
            let flags = d[i + 2]
            i += 3
            if flags & 0x80 != 0 { i += 2 }
            if flags & 0x40 != 0, i < d.count { i += 1 + Int(d[i]) }
            if flags & 0x20 != 0 { i += 2 }
            guard i < d.count, d[i] == 0x04 else { return nil }
            i += 1
            guard let n = length(&i) else { return nil }
            let end = min(d.count, i + n)
            i += 13
            while i < end {
                let tag = d[i]
                i += 1
                guard let m = length(&i), i + m <= d.count else { return nil }
                if tag == 0x05 { return m > 0 ? Data(d[i..<(i + m)]) : nil }
                i += m
            }
            return nil
        }
        return nil
    }

    /// ALAC CodecPrivate: the 24-byte ALACSpecificConfig inside an `alac` atom (36 bytes), the form ffmpeg and
    /// Apple's decoder both accept. The cookie may be bare, or wrapped in `frma` / `alac` atoms.
    static func alacConfig(_ cookie: Data) -> Data? {
        var d = Data(cookie)
        if d.count >= 12, d[4..<8].elementsEqual("frma".utf8) { d = Data(d.dropFirst(12)) }
        if d.count >= 12, d[4..<8].elementsEqual("alac".utf8) { d = Data(d.dropFirst(12)) }
        guard d.count >= 24 else { return nil }
        var atom = withUnsafeBytes(of: UInt32(36).bigEndian) { Data($0) }
        atom.append(Data("alac".utf8))
        atom.append(contentsOf: [0, 0, 0, 0])
        atom.append(d.prefix(24))
        return atom
    }
}

enum MatroskaLanguage {
    static let terminologyToBibliographic = Dictionary(uniqueKeysWithValues: LanguageCodes.bibliographicToTerminology.map { ($1, $0) })

    /// ISO 639-2 (bibliographic form, as Matroska uses it), "und" when unknown.
    static func code(_ raw: String?) -> String {
        guard var c = raw?.lowercased(), !c.isEmpty else { return "und" }
        if let primary = c.split(separator: "-").first.map(String.init), primary.count == 2 {
            c = LanguageCodes.twoToThree[primary] ?? "und"
        }
        guard c.count == 3, c.allSatisfy({ $0.isLetter && $0.isASCII }) else { return "und" }
        return terminologyToBibliographic[c] ?? c
    }
}

func nanoseconds(_ t: CMTime) -> Int64 {
    guard t.isNumeric else { return 0 }
    return CMTimeConvertScale(t, timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value
}

// MARK: - Muxer

final class MatroskaMuxer: @unchecked Sendable {
    private struct Packet {
        var data: Data
        /// Movie presentation time.
        var pts: Int64
        /// Interleaving order: decode time for video, presentation time otherwise.
        var order: Int64
        var key: Bool
        var duration: Int64?
        var discard: Int64 = 0
    }

    private final class Lane {
        let plan: MatroskaPlan.Track
        let number: Int
        let output: AVAssetReaderTrackOutput
        var pending: [Packet] = []
        var head = 0
        var finished = false
        var buffers = 0
        var trimStart: Int64?
        var codecDelay: Int64 = 0
        init(plan: MatroskaPlan.Track, number: Int, output: AVAssetReaderTrackOutput) {
            self.plan = plan
            self.number = number
            self.output = output
        }
        var available: Int { pending.count - head }
        var next: Packet? { head < pending.count ? pending[head] : nil }
    }

    private struct Cue {
        var time: Int64
        var track: Int
        var cluster: Int64
        var relative: Int64
    }

    private let plan: MatroskaPlan
    private let url: URL
    private let metadata: RewrapMetadata
    private let control: JobControl?
    private let progress: ((Double) -> Void)?

    private var out: OutputFile!
    private var segmentData: Int64 = 0
    private var shift: Int64 = 0
    private struct Cluster {
        var offset: Int64
        var data: Int64
        var time: Int64
        var orderStart: Int64
        var blocks = 0
    }

    private var cluster: Cluster?
    private var cues: [Cue] = []
    private var hasVideo = false

    init(plan: MatroskaPlan, url: URL, metadata: RewrapMetadata, control: JobControl?, progress: ((Double) -> Void)?) {
        self.plan = plan
        self.url = url
        self.metadata = metadata
        self.control = control
        self.progress = progress
    }

    func run(isCancelled: () -> Bool) throws {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: plan.asset) } catch { throw TranscodeError.readerFailed(error.localizedDescription) }
        var lanes: [Lane] = []
        for (i, t) in plan.tracks.enumerated() {
            let o = AVAssetReaderTrackOutput(track: t.track, outputSettings: nil)
            o.alwaysCopiesSampleData = false
            guard reader.canAdd(o) else { continue }
            reader.add(o)
            lanes.append(Lane(plan: t, number: i + 1, output: o))
        }
        guard reader.startReading() else { throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "couldn't start reading") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        hasVideo = lanes.contains { $0.plan.kind == .video }

        // Read ahead: the first audio buffer states the encoder priming, and the first video frames how far
        // presentation times reach below zero.
        for l in lanes { try refill(l, count: l.plan.kind == .video ? 16 : 1) }
        for l in lanes where l.plan.primed {
            let first = l.next?.pts ?? 0
            l.codecDelay = l.trimStart ?? max(0, -first)
        }
        let earliest = lanes.compactMap { l in l.pending.map(\.pts).min().map { $0 + l.codecDelay } }.min() ?? 0
        shift = max(0, -earliest)

        out = try OutputFile(url: url)
        try writeHeader(lanes)

        var written = 0
        let total = Double(max(1, plan.durationNs))
        while true {
            if isCancelled() { throw TranscodeError.cancelled }
            if written % 64 == 0 { try control?.checkpoint() }
            var best: Lane?
            for l in lanes {
                if l.available == 0, !l.finished { try refill(l, count: 1) }
                guard let p = l.next else { continue }
                if best == nil || p.order + l.codecDelay < best!.next!.order + best!.codecDelay { best = l }
            }
            guard let lane = best, let p = lane.next else { break }
            lane.head += 1
            if lane.head > 256 {
                lane.pending.removeFirst(lane.head)
                lane.head = 0
            }
            try writeBlock(p, lane: lane)
            written += 1
            if written % 200 == 0, let progress { progress(min(1, Double(p.pts) / total)) }
        }
        if reader.status == .failed { throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "reading failed") }
        try closeCluster()
        try finish()
        progress?(1)
    }

    // MARK: Reading

    private func refill(_ lane: Lane, count: Int) throws {
        while lane.available < count, !lane.finished {
            guard let sb = lane.output.copyNextSampleBuffer() else {
                lane.finished = true
                return
            }
            guard CMSampleBufferGetNumSamples(sb) > 0, let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var data = Data(count: length)
            let st = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            guard st == noErr else { throw TranscodeError.readerFailed("couldn't read a sample (\(st))") }
            if lane.head > 0 {
                lane.pending.removeFirst(lane.head)
                lane.head = 0
            }
            switch lane.plan.kind {
            case .video: splitVideo(sb, data, lane)
            case .audio: splitAudio(sb, data, lane)
            case .subtitle: splitText(sb, data, lane)
            }
            lane.buffers += 1
        }
    }

    private func splitVideo(_ sb: CMSampleBuffer, _ data: Data, _ lane: Lane) {
        let n = CMSampleBufferGetNumSamples(sb)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        var offset = 0
        for i in 0..<n {
            var timing = CMSampleTimingInfo()
            CMSampleBufferGetSampleTimingInfo(sb, at: i, timingInfoOut: &timing)
            let size = n == 1 ? data.count : CMSampleBufferGetSampleSize(sb, at: i)
            guard size > 0, offset + size <= data.count else { break }
            let notSync = (attachments.map { $0.count > i ? $0[i] : $0.first } ?? nil)?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            let pts = nanoseconds(timing.presentationTimeStamp) + lane.plan.offsetNs
            let dts = timing.decodeTimeStamp.isNumeric ? nanoseconds(timing.decodeTimeStamp) + lane.plan.offsetNs : pts
            lane.pending.append(Packet(data: n == 1 ? data : data.subdata(in: offset..<(offset + size)), pts: pts, order: dts, key: !notSync,
                                       duration: timing.duration.isNumeric ? nanoseconds(timing.duration) : nil))
            offset += size
        }
    }

    private func splitAudio(_ sb: CMSampleBuffer, _ data: Data, _ lane: Lane) {
        guard let asbd = lane.plan.asbd else { return }
        let rate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000
        let start = nanoseconds(CMSampleBufferGetPresentationTimeStamp(sb)) + lane.plan.offsetNs
        func time(_ frames: Int) -> Int64 { Int64((Double(frames) * 1e9 / rate).rounded()) }
        if lane.buffers == 0, let trim = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil) as? NSDictionary {
            let t = CMTimeMakeFromDictionary(trim)
            if t.isNumeric { lane.trimStart = nanoseconds(t) }
        }
        var trimEnd: Int64 = 0
        if let trim = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, attachmentModeOut: nil) as? NSDictionary {
            let t = CMTimeMakeFromDictionary(trim)
            if t.isNumeric { trimEnd = nanoseconds(t) }
        }
        let first = lane.pending.count

        if asbd.mFormatID == kAudioFormatLinearPCM {
            let bpf = Int(max(1, asbd.mBytesPerFrame))
            let frames = data.count / bpf
            let chunk = max(1, Int(rate / 20))
            var f = 0
            while f < frames {
                let n = min(chunk, frames - f)
                lane.pending.append(Packet(data: data.subdata(in: (f * bpf)..<((f + n) * bpf)), pts: start + time(f), order: start + time(f),
                                           key: true, duration: time(n)))
                f += n
            }
        } else {
            var descPtr: UnsafePointer<AudioStreamPacketDescription>?
            var descBytes = 0
            CMSampleBufferGetAudioStreamPacketDescriptionsPtr(sb, packetDescriptionsPointerOut: &descPtr, sizeOut: &descBytes)
            let count = descBytes / MemoryLayout<AudioStreamPacketDescription>.size
            var descs: [AudioStreamPacketDescription] = []
            if let descPtr, count > 0 {
                descs = Array(UnsafeBufferPointer(start: descPtr, count: count))
            } else if asbd.mBytesPerPacket > 0 {
                let per = Int(asbd.mBytesPerPacket)
                descs = stride(from: 0, to: data.count, by: per).map {
                    AudioStreamPacketDescription(mStartOffset: Int64($0), mVariableFramesInPacket: 0, mDataByteSize: UInt32(min(per, data.count - $0)))
                }
            } else {
                descs = [AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))]
            }
            var frames = 0
            for d in descs {
                let s = Int(d.mStartOffset), e = s + Int(d.mDataByteSize)
                guard e <= data.count, e > s else { continue }
                let packet = data.subdata(in: s..<e)
                var n = Int(d.mVariableFramesInPacket)
                if n == 0 {
                    switch asbd.mFormatID {
                    case kAudioFormatOpus: n = ForeignCodecs.opusSamples(packet)
                    case kAudioFormatFLAC: n = FLACFrame.blockSize(packet) ?? Int(asbd.mFramesPerPacket)
                    default: n = Int(asbd.mFramesPerPacket)
                    }
                }
                let pts = start + time(frames)
                lane.pending.append(Packet(data: packet, pts: pts, order: pts, key: true, duration: time(n)))
                frames += n
            }
        }
        // End trimming (encoder padding): DiscardPadding on the trailing packets, for codecs whose packets always
        // decode to a fixed length. ALAC, FLAC and PCM packets already hold exactly their samples.
        let fixedLength: Set<AudioFormatID> = [kAudioFormatOpus, kAudioFormatAC3, kAudioFormatEnhancedAC3, kAudioFormatMPEGLayer3,
                                               kAudioFormatMPEGLayer2, kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE,
                                               kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD]
        if !fixedLength.contains(asbd.mFormatID) { trimEnd = 0 }
        var k = lane.pending.count - 1
        while trimEnd > 0, k >= first {
            let d = lane.pending[k].duration ?? trimEnd
            let take = min(d, trimEnd)
            lane.pending[k].discard = take
            trimEnd -= take
            k -= 1
        }
    }

    private func splitText(_ sb: CMSampleBuffer, _ data: Data, _ lane: Lane) {
        let n = CMSampleBufferGetNumSamples(sb)
        var offset = 0
        for i in 0..<n {
            var timing = CMSampleTimingInfo()
            CMSampleBufferGetSampleTimingInfo(sb, at: i, timingInfoOut: &timing)
            let size = n == 1 ? data.count : CMSampleBufferGetSampleSize(sb, at: i)
            defer { offset += size }
            guard size > 2, offset + size <= data.count else { continue }
            let length = Int(data[offset]) << 8 | Int(data[offset + 1])
            guard length > 0, offset + 2 + length <= data.count else { continue }
            let text = data.subdata(in: (offset + 2)..<(offset + 2 + length))
            guard !String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let pts = nanoseconds(timing.presentationTimeStamp) + lane.plan.offsetNs
            lane.pending.append(Packet(data: text, pts: pts, order: pts, key: true,
                                       duration: timing.duration.isNumeric ? nanoseconds(timing.duration) : nil))
        }
    }

    // MARK: Header

    private enum ID {
        static let segment: UInt32 = 0x1853_8067
        static let seekHead: UInt32 = 0x114D_9B74
        static let info: UInt32 = 0x1549_A966
        static let tracks: UInt32 = 0x1654_AE6B
        static let chapters: UInt32 = 0x1043_A770
        static let attachments: UInt32 = 0x1941_A469
        static let tags: UInt32 = 0x1254_C367
        static let cluster: UInt32 = 0x1F43_B675
        static let cues: UInt32 = 0x1C53_BB6B
    }

    private let seekHeadReserve = 160
    private var seekHeadOffset: Int64 = 0
    private var segmentSizeOffset: Int64 = 0
    private var positions: [(UInt32, Int64)] = []

    private func writeHeader(_ lanes: [Lane]) throws {
        let E = EBMLWriter.self
        try out.write(E.master(0x1A45_DFA3, [
            E.uint(0x4286, 1), E.uint(0x42F7, 1), E.uint(0x42F2, 4), E.uint(0x42F3, 8),
            E.string(0x4282, "matroska"), E.uint(0x4287, 4), E.uint(0x4285, 2),
        ]))
        try out.write(E.id(ID.segment))
        segmentSizeOffset = out.position
        try out.write(E.vint(0, minLength: 8))
        segmentData = out.position
        seekHeadOffset = out.position
        try out.write(E.void(total: seekHeadReserve))

        // Info
        var info = [E.uint(0x2A_D7B1, 1_000_000), E.string(0x4D80, ContainerRewriter.vendor), E.string(0x5741, ContainerRewriter.vendor),
                    E.float(0x4489, Double(plan.durationNs + shift) / 1e6),
                    E.element(0x73A4, Data((0..<16).map { _ in UInt8.random(in: 0...255) }))]
        if let title = metadata.title, !title.isEmpty { info.append(E.string(0x7BA9, title)) }
        try top(ID.info, E.master(ID.info, info))

        // Tracks
        var entries: [Data] = []
        var firstOfKind: Set<String> = []
        for l in lanes {
            let p = l.plan
            let kindName = "\(p.kind)"
            let isDefault = p.kind != .subtitle && firstOfKind.insert(kindName).inserted
            var e = [E.uint(0xD7, UInt64(l.number)), E.uint(0x73C5, UInt64(l.number)),
                     E.uint(0x83, p.kind == .video ? 1 : p.kind == .audio ? 2 : 17),
                     E.uint(0xB9, p.enabled ? 1 : 0), E.uint(0x88, isDefault ? 1 : 0), E.uint(0x9C, 0),
                     E.string(0x22_B59C, p.language), E.string(0x86, p.codecID)]
            var priv = p.codecPrivate
            if p.codecID == "A_OPUS", var head = priv, head.count >= 12 {
                let preSkip = Int((Double(l.codecDelay) * 48000 / 1e9).rounded())
                head[10] = UInt8(preSkip & 0xFF)
                head[11] = UInt8(preSkip >> 8 & 0xFF)
                priv = head
            }
            if let priv { e.append(E.element(0x63A2, priv)) }
            if let dd = p.defaultDurationNs, dd > 0 { e.append(E.uint(0x23_E383, UInt64(dd))) }
            if l.codecDelay > 0 { e.append(E.uint(0x56AA, UInt64(l.codecDelay))) }
            if p.codecID == "A_OPUS" { e.append(E.uint(0x56BB, 80_000_000)) }
            switch p.kind {
            case .video: e.append(E.master(0xE0, p.settings))
            case .audio: e.append(E.master(0xE1, p.settings))
            case .subtitle: break
            }
            entries.append(E.master(0xAE, e))
        }
        try top(ID.tracks, E.master(ID.tracks, entries))

        // Chapters
        let chapters = plan.chapters.filter { $0.start * 1e9 < Double(plan.durationNs) }
        if !chapters.isEmpty {
            var edition = [E.uint(0x45BC, 1), E.uint(0x45DB, 1)]
            for (i, c) in chapters.enumerated() {
                let start = Int64((c.start * 1e9).rounded()) + shift
                let end = i + 1 < chapters.count ? Int64((chapters[i + 1].start * 1e9).rounded()) + shift
                    : max(start, Int64(((c.start + c.duration) * 1e9).rounded()) + shift)
                edition.append(E.master(0xB6, [
                    E.uint(0x73C4, UInt64(i + 1)), E.uint(0x91, UInt64(max(0, start))), E.uint(0x92, UInt64(max(0, end))),
                    E.master(0x80, [E.string(0x85, c.title), E.string(0x437C, "eng")]),
                ]))
            }
            try top(ID.chapters, E.master(ID.chapters, [E.master(0x45B9, edition)]))
        }

        // Attachments
        if let art = metadata.artwork, !art.isEmpty {
            let mime = metadata.artworkMIMEType
            try top(ID.attachments, E.master(ID.attachments, [E.master(0x61A7, [
                E.string(0x467E, "Cover"), E.string(0x466E, mime == "image/png" ? "cover.png" : "cover.jpg"),
                E.string(0x4660, mime), E.element(0x465C, art), E.uint(0x46AE, UInt64.random(in: 1...UInt64.max)),
            ])]))
        }

        // Tags
        let pairs: [(String, String?)] = [("TITLE", metadata.title), ("ARTIST", metadata.artist), ("ALBUM", metadata.album),
                                          ("DATE_RELEASED", metadata.year), ("COMMENT", metadata.comment)]
        let simple = pairs.compactMap { name, value -> Data? in
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
            return E.master(0x67C8, [E.string(0x45A3, name), E.string(0x447A, "und"), E.string(0x4487, v)])
        }
        if !simple.isEmpty {
            try top(ID.tags, E.master(ID.tags, [E.master(0x7373, [E.master(0x63C0, [E.uint(0x68CA, 50)])] + simple)]))
        }
    }

    private func top(_ id: UInt32, _ element: Data) throws {
        positions.append((id, out.position - segmentData))
        try out.write(element)
    }

    // MARK: Clusters

    private func ms(_ ns: Int64) -> Int64 { (ns + 500_000) / 1_000_000 }

    private func writeBlock(_ p: Packet, lane: Lane) throws {
        let time = max(0, ms(p.pts + lane.codecDelay + shift))
        let order = ms(p.order + lane.codecDelay + shift)
        let video = lane.plan.kind == .video
        if let c = cluster {
            let age = order - c.orderStart
            let rel = time - c.time
            let split = hasVideo ? (video && p.key && age >= 950) || age >= 5000 : age >= 1000
            if split || rel > Int64(Int16.max) || rel < Int64(Int16.min) { try closeCluster() }
        }
        if cluster == nil { try openCluster(time: max(0, min(time, order)), order: order) }
        guard let c = cluster else { return }
        let rel = Int16(clamping: time - c.time)
        let blockOffset = out.position
        if video && p.key || (!hasVideo && lane.plan.kind == .audio && c.blocks == 0) {
            cues.append(Cue(time: time, track: lane.number, cluster: c.offset - segmentData, relative: blockOffset - c.data))
        }

        cluster?.blocks += 1
        let track = EBMLWriter.vint(UInt64(lane.number))
        var head = track
        head.append(contentsOf: [UInt8(UInt16(bitPattern: rel) >> 8), UInt8(UInt16(bitPattern: rel) & 0xFF)])
        if lane.plan.kind == .subtitle || p.discard > 0 {
            head.append(0)
            var extra = Data()
            if lane.plan.kind == .subtitle { extra += EBMLWriter.uint(0x9B, UInt64(max(1, ms(p.duration ?? 2_000_000_000)))) }
            if p.discard > 0 { extra += EBMLWriter.sint(0x75A2, p.discard) }
            let blockSize = head.count + p.data.count
            let block = EBMLWriter.header(0xA1, size: blockSize)
            try out.write(EBMLWriter.header(0xA0, size: block.count + blockSize + extra.count))
            try out.write(block + head)
            try out.write(p.data)
            try out.write(extra)
        } else {
            head.append(p.key ? 0x80 : 0)
            try out.write(EBMLWriter.header(0xA3, size: head.count + p.data.count) + head)
            try out.write(p.data)
        }
    }

    private func openCluster(time: Int64, order: Int64) throws {
        let offset = out.position
        try out.write(EBMLWriter.id(ID.cluster) + EBMLWriter.vint(0, minLength: 8))
        let data = out.position
        try out.write(EBMLWriter.uint(0xE7, UInt64(time)))
        cluster = Cluster(offset: offset, data: data, time: time, orderStart: order)
    }

    private func closeCluster() throws {
        guard let c = cluster else { return }
        cluster = nil
        try out.patch(at: c.offset + 4, EBMLWriter.vint(UInt64(out.position - c.data), minLength: 8))
    }

    private func finish() throws {
        let E = EBMLWriter.self
        if !cues.isEmpty {
            let points = cues.map { c in
                E.master(0xBB, [E.uint(0xB3, UInt64(c.time)), E.master(0xB7, [
                    E.uint(0xF7, UInt64(c.track)), E.uint(0xF1, UInt64(c.cluster)), E.uint(0xF0, UInt64(c.relative)),
                ])])
            }
            try top(ID.cues, E.master(ID.cues, points))
        }
        let seeks = positions.map { id, pos in
            E.master(0x4DBB, [E.element(0x53AB, E.id(id)), E.uint(0x53AC, UInt64(pos))])
        }
        let body = seeks.reduce(Data(), +)
        var seekHead = E.element(ID.seekHead, body)
        var rest = seekHeadReserve - seekHead.count
        if rest == 1 {
            seekHead = E.id(ID.seekHead) + E.vint(UInt64(body.count), minLength: 2) + body
            rest = 0
        }
        if rest >= 2 { seekHead += E.void(total: rest) }
        if rest >= 0 { try out.patch(at: seekHeadOffset, seekHead) }
        try out.patch(at: segmentSizeOffset, E.vint(UInt64(out.position - segmentData), minLength: 8))
        try out.close()
    }
}
