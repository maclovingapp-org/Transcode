import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

/// Rewraps a foreign container (MKV/WebM) into a QuickTime movie without touching the video: video packets are
/// copied as-is, audio is copied when MOV can hold it and decoded to PCM otherwise, text subtitles become tx3g
/// tracks and chapters become a chapter track. The result opens everywhere AVFoundation does.
final class Remuxer {
    struct Outcome {
        var notes: [String]
        var hasVideo: Bool
        var hasAudio: Bool
    }

    enum Failure: Error {
        case nothingUsable([String])
        case writer(String)
        case cancelled
    }

    private let demuxer: ForeignDemuxer
    private let output: URL
    private var notes: [String] = []
    /// Opens the file a second time, to find out whether a track that has run dry has anything left.
    private let reopen: (() throws -> ForeignDemuxer)?
    private let maxQueuedBytes: Int
    private let maxQueuedSamples: Int

    init(demuxer: ForeignDemuxer, output: URL, maxQueuedBytes: Int = 256 << 20, maxQueuedSamples: Int = 4000, reopen: (() throws -> ForeignDemuxer)? = nil) {
        self.demuxer = demuxer
        self.output = output
        self.maxQueuedBytes = maxQueuedBytes
        self.maxQueuedSamples = maxQueuedSamples
        self.reopen = reopen
    }

    // MARK: - Track plumbing

    private class Lane {
        let track: ForeignTrack
        let input: AVAssetWriterInput
        var queue: [CMSampleBuffer] = []
        var finished = false
        /// All of this lane's samples are queued up front (chapters): finish as soon as they're written, or the
        /// writer would hold the other tracks back waiting for more.
        var complete = false
        /// Packets of this track read so far.
        var packets = 0
        /// Latest presentation end appended, in seconds (for subtitle gap filling).
        var appendedUntil: Double = 0
        init(track: ForeignTrack, input: AVAssetWriterInput) {
            self.track = track
            self.input = input
        }
    }

    private final class VideoLane: Lane {
        let format: CMVideoFormatDescription
        let timescale: CMTimeScale
        /// Frame duration in `timescale` ticks when timestamps can be snapped to a constant-rate grid.
        let frameTicks: Int64?
        let defaultTicks: Int64?
        let reorder: DTSRebuilder?
        /// Previous frame's (snapped) timestamp, in decode order.
        var lastTicks: Int64?
        init(track: ForeignTrack, input: AVAssetWriterInput, format: CMVideoFormatDescription, reorders: Bool, delay: Int64?) {
            self.format = format
            let grid = Self.grid(track.defaultDuration)
            timescale = grid.timescale
            frameTicks = grid.frameTicks
            defaultTicks = track.defaultDuration.map { Remuxer.ticks($0, grid.timescale) }
            reorder = reorders ? DTSRebuilder(delay: delay.map { Remuxer.ticks($0, grid.timescale) }) : nil
            super.init(track: track, input: input)
        }

        /// Picks a timescale that represents the frame rate exactly (29.97 → 30000/1001).
        static func grid(_ defaultDuration: Int64?) -> (timescale: CMTimeScale, frameTicks: Int64?) {
            guard let dd = defaultDuration, dd > 0 else { return (90000, nil) }
            let fps = 1e9 / Double(dd)
            for base in [24.0, 30, 48, 60, 120] {
                let ntsc = base * 1000 / 1001
                if abs(fps - ntsc) / ntsc < 0.0005 { return (CMTimeScale(base * 1000), 1001) }
            }
            let rounded = fps.rounded()
            if rounded >= 1, abs(fps - rounded) / rounded < 0.0005, 90000.truncatingRemainder(dividingBy: rounded) == 0 {
                return (90000, Int64(90000 / rounded))
            }
            return (90000, nil)
        }
    }

    private final class AudioLane: Lane {
        let format: CMAudioFormatDescription
        let spec: ForeignCodecs.Audio
        let decoder: AudioDecoder?
        let rate: Double
        /// Running output position (frames) for decoded audio, which is written contiguously.
        var nextFrame: Int64?
        /// Decoder output that precedes the packet's timestamp (Opus pre-skip), in frames.
        var delayFrames: Int64 = 0
        /// Session start in frames; decoded audio before it is dropped.
        var firstFrame: Int64 = 0
        /// The decoder has handed over its last samples.
        var drained = false
        init(track: ForeignTrack, input: AVAssetWriterInput, format: CMAudioFormatDescription, spec: ForeignCodecs.Audio, decoder: AudioDecoder?) {
            self.format = format
            self.spec = spec
            self.decoder = decoder
            rate = decoder?.output.mSampleRate ?? spec.asbd.mSampleRate
            super.init(track: track, input: input)
        }
    }

    private final class TextLane: Lane {
        let format: CMFormatDescription
        let kind: ForeignCodecs.SubtitleKind
        init(track: ForeignTrack, input: AVAssetWriterInput, format: CMFormatDescription, kind: ForeignCodecs.SubtitleKind) {
            self.format = format
            self.kind = kind
            super.init(track: track, input: input)
        }
    }

    // MARK: - Run

    func run(progress: (Double) -> Void, isCancelled: () -> Bool) throws -> Outcome {
        let usable = demuxer.tracks.filter { $0.kind != .other }
        for t in usable where t.unsupportedEncoding {
            notes.append("Skipped \(describe(t)): it's encrypted or uses an unusual compression.")
        }
        let tracks = usable.filter { !$0.unsupportedEncoding }

        // Read ahead: VP9 needs a keyframe to build its configuration from, and reordering codecs need a few dozen
        // frames to measure how far decode order runs ahead of presentation order.
        var preroll: [ForeignPacket] = []
        var firstFrames: [Int: Data] = [:]
        let needFirst = Set(tracks.filter { $0.kind == .video && ForeignCodecs.needsFirstFrame($0.codecID) }.map(\.number))
        let reordering = Set(tracks.filter { $0.kind == .video && ForeignCodecs.mayReorder($0.codecID) }.map(\.number))
        var framesSeen: [Int: Int] = [:]
        var prerollBytes = 0
        while !Set(firstFrames.keys).isSuperset(of: needFirst) || preroll.count < 8 || reordering.contains(where: { framesSeen[$0, default: 0] < 48 }) {
            guard let p = try demuxer.nextPacket() else { break }
            preroll.append(p)
            framesSeen[p.track, default: 0] += p.frames.count
            prerollBytes += p.frames.reduce(0) { $0 + $1.count }
            if needFirst.contains(p.track), p.keyframe, firstFrames[p.track] == nil, let f = p.frames.first { firstFrames[p.track] = f }
            if prerollBytes > 96 << 20 || preroll.count > 4000 { break }
        }

        // Timeline: the earliest media packet lands at `shift`, which is the largest reorder delay of any video track.
        // That keeps every rebuilt decode timestamp ≥ 0; AVAssetWriter would otherwise slide that track later and
        // break A/V sync. The session starts at `shift`, so the movie still begins with the first frame at 0.
        let mediaNumbers = Set(tracks.filter { $0.kind == .video || $0.kind == .audio }.map(\.number))
        let minPTS = preroll.filter { mediaNumbers.contains($0.track) }.map(\.pts).min() ?? 0
        var delays: [Int: Int64] = [:]
        for n in reordering {
            let pts = preroll.filter { $0.track == n }.map(\.pts)
            // Real reorder delays are a few frames; a timestamp jump must not push the whole movie later.
            let d = min(zip(pts.sorted(), pts).map { $0 - $1 }.max() ?? 0, 10_000_000_000)
            let frame = tracks.first { $0.number == n }?.defaultDuration ?? 33_333_333
            delays[n] = d > 0 ? d + frame / 4 : 0 // a little headroom for irregular timestamps
        }
        let shift = delays.values.max() ?? 0
        let origin = minPTS - shift
        let sessionStart = Double(shift) / 1e9

        try? FileManager.default.removeItem(at: output)
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: output, fileType: .mov) } catch { throw Failure.writer(error.localizedDescription) }
        writer.shouldOptimizeForNetworkUse = false

        var lanes: [Int: Lane] = [:]
        var videoLanes: [VideoLane] = []
        var audioLanes: [AudioLane] = []
        var textLanes: [TextLane] = []
        var failures: [String] = []
        var decodeFailures: [String] = []

        // Video.
        for t in tracks where t.kind == .video {
            switch ForeignCodecs.video(t, firstFrame: firstFrames[t.number]) {
            case .success(let v):
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: v.format)
                input.expectsMediaDataInRealTime = false
                if let lang = Self.languageCode(t) { input.languageCode = lang }
                guard writer.canAdd(input) else { failures.append(describe(t)); continue }
                writer.add(input)
                let lane = VideoLane(track: t, input: input, format: v.format, reorders: v.reorders, delay: delays[t.number])
                lanes[t.number] = lane
                videoLanes.append(lane)
            case .failure(let u):
                failures.append(u.what)
            }
        }
        if !failures.isEmpty, videoLanes.isEmpty, tracks.contains(where: { $0.kind == .video }) {
            throw Failure.nothingUsable(failures)
        }
        for f in failures { notes.append("Skipped a \(f) track: macOS can't decode it.") }

        // Audio.
        for t in tracks where t.kind == .audio {
            switch ForeignCodecs.audio(t) {
            case .success(let spec):
                if let lane = makeAudioLane(t, spec: spec, writer: writer) {
                    lane.firstFrame = Self.ticks(shift, CMTimeScale(lane.rate.rounded()))
                    lanes[t.number] = lane
                    audioLanes.append(lane)
                } else {
                    notes.append("Skipped \(describe(t)): macOS couldn't decode its \(spec.name) audio.")
                    decodeFailures.append("\(spec.name) audio")
                }
            case .failure(let u):
                notes.append("Skipped \(describe(t)): macOS has no decoder for \(u.what).")
            }
        }
        guard !videoLanes.isEmpty || !audioLanes.isEmpty else {
            throw Failure.nothingUsable(decodeFailures + tracks.compactMap { t in
                switch t.kind {
                case .video: if case .failure(let u) = ForeignCodecs.video(t, firstFrame: firstFrames[t.number]) { return u.what }
                case .audio: if case .failure(let u) = ForeignCodecs.audio(t) { return u.what }
                default: break
                }
                return nil
            })
        }

        // Text subtitles.
        let size = videoLanes.first.map { (w: max(320, $0.track.width), h: max(240, $0.track.height)) } ?? (w: 1280, h: 720)
        for t in tracks where t.kind == .subtitle {
            switch ForeignCodecs.subtitle(t) {
            case .success(let kind):
                guard let fd = TX3G.formatDescription(width: size.w, height: size.h) else { continue }
                let input = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: fd)
                input.expectsMediaDataInRealTime = false
                if let lang = Self.languageCode(t) { input.languageCode = lang }
                guard writer.canAdd(input) else { continue }
                writer.add(input)
                let lane = TextLane(track: t, input: input, format: fd, kind: kind)
                lane.appendedUntil = sessionStart
                lanes[t.number] = lane
                textLanes.append(lane)
            case .failure(let u):
                notes.append("Skipped \(u.what)\(t.language.map { " (\(Locale.current.localizedString(forLanguageCode: $0) ?? $0))" } ?? ""): only text subtitles can be carried over.")
            }
        }

        // Chapters.
        var chapterLane: Lane?
        let duration = demuxer.duration
        if !demuxer.chapters.isEmpty, let fd = ChapterWriter.formatDescription() {
            let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: fd)
            input.expectsMediaDataInRealTime = false
            input.marksOutputTrackAsEnabled = false
            if writer.canAdd(input) {
                writer.add(input)
                let anchor: AVAssetWriterInput? = videoLanes.first?.input ?? audioLanes.first?.input
                if let anchor, anchor.canAddTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue) {
                    anchor.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                }
                let total = duration ?? (demuxer.chapters.last.map { $0.start + max($0.duration, 1) } ?? 0)
                let lane = Lane(track: ForeignTrack(number: -1, kind: .other, codecID: "chapters"), input: input)
                lane.queue = ChapterWriter.samples(demuxer.chapters, offset: Double(minPTS) / 1e9, outputDuration: total,
                                                   sessionStart: sessionStart, format: fd)
                lane.complete = true
                chapterLane = lane.queue.isEmpty ? nil : lane
            }
        }

        if let title = demuxer.title, !title.isEmpty {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierTitle
            item.value = title as NSString
            item.extendedLanguageTag = "und"
            writer.metadata = [item]
        }

        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "couldn't start writing") }
        writer.startSession(atSourceTime: CMTime(value: shift, timescale: 1_000_000_000))

        let allLanes: [Lane] = videoLanes + audioLanes + textLanes + (chapterLane.map { [$0] } ?? [])
        var eof = false
        var packetsSinceProgress = 0
        var stalledSince: Date?
        var totals: [Int: Int]? // packets per track in the whole file, counted only if the writer gets stuck
        var mediaTime = 0.0 // furthest media presentation time queued, seconds

        func route(_ p: ForeignPacket) throws {
            guard let lane = lanes[p.track] else { return }
            lane.packets += 1
            let rel = p.pts - origin
            switch lane {
            case let v as VideoLane:
                enqueueVideo(p, rel: rel, lane: v)
            case let a as AudioLane:
                try enqueueAudio(p, rel: rel, lane: a)
            case let s as TextLane:
                enqueueText(p, rel: rel, lane: s)
            default: break
            }
            if lane is VideoLane || lane is AudioLane { mediaTime = max(mediaTime, Double(rel) / 1e9) }
        }

        for p in preroll { try route(p) }
        preroll.removeAll()

        while true {
            if isCancelled() {
                writer.cancelWriting()
                throw Failure.cancelled
            }
            if writer.status == .failed { throw Failure.writer(writer.error?.localizedDescription ?? "writing failed") }

            // Keep text tracks contiguous up to a second behind the media so the writer never waits on them.
            for s in textLanes where !s.finished {
                let until = mediaTime - 1
                if until > s.appendedUntil + 0.5, let gap = TX3G.sample(text: "", start: Self.time(s.appendedUntil), duration: Self.time(until - s.appendedUntil), format: s.format) {
                    s.queue.append(gap)
                    s.appendedUntil = until
                }
            }

            var progressed = false
            for lane in allLanes where !lane.finished {
                while !lane.queue.isEmpty, lane.input.isReadyForMoreMediaData {
                    let sample = lane.queue.removeFirst()
                    guard lane.input.append(sample) else {
                        throw Failure.writer(writer.error?.localizedDescription ?? "couldn't append a \(describe(lane.track)) sample")
                    }
                    progressed = true
                }
                if eof || lane.complete, lane.queue.isEmpty {
                    lane.input.markAsFinished()
                    lane.finished = true
                    progressed = true
                }
            }
            if allLanes.allSatisfy(\.finished) { break }

            let pendingCount = allLanes.reduce(0) { $0 + $1.queue.count }
            // Frame counts alone would let 4K ProRes queue up gigabytes.
            let queuedBytes = videoLanes.reduce(0) { $0 + $1.queue.reduce(0) { $0 + CMSampleBufferGetTotalSampleSize($1) } }
            // A badly interleaved file may need more than usual, once it's known that the missing track does go on.
            let roomy = queuedBytes < (totals == nil ? maxQueuedBytes : maxQueuedBytes * 8)
            if progressed { stalledSince = nil }
            // After a long gap one track can hold hours of silence while the writer waits for the other.
            let starved = !progressed && roomy && (videoLanes + audioLanes).contains { $0.queue.isEmpty }
            if !eof, (pendingCount < 256 && roomy) || (!progressed && pendingCount < maxQueuedSamples) || starved {
                // Read more: either something is waiting for data, or nothing could be appended yet.
                var read = 0
                var readBytes = 0
                while read < 64, readBytes < maxQueuedBytes / 4 {
                    guard let p = try demuxer.nextPacket() else { eof = true; break }
                    readBytes += p.frames.reduce(0) { $0 + $1.count }
                    try route(p)
                    read += 1
                }
                if eof {
                    try flush(videoLanes: videoLanes, audioLanes: audioLanes, textLanes: textLanes, duration: duration, mediaTime: mediaTime)
                }
                packetsSinceProgress += read
                if packetsSinceProgress > 200 {
                    packetsSinceProgress = 0
                    progress(demuxer.totalBytes > 0 ? Double(demuxer.bytesRead) / Double(demuxer.totalBytes) : 0)
                }
            } else if !progressed {
                // The writer is busy (or waiting on a track that has run dry); give it a moment.
                let since = stalledSince ?? Date()
                stalledSince = since
                // The writer holds everything back for a track that has run dry. If that track is over (sound that ends
                // long before the picture), say so; reading on until the end of the file could take gigabytes.
                let dry = (videoLanes + audioLanes).filter { !$0.finished && !$0.complete && $0.queue.isEmpty }
                if let reopen, !dry.isEmpty, totals != nil || Date().timeIntervalSince(since) > 0.5 {
                    if totals == nil { totals = try Self.countPackets(reopen(), isCancelled: isCancelled) }
                    for lane in dry where lane.packets >= totals?[lane.track.number] ?? 0 {
                        if let audio = lane as? AudioLane { try drain(audio) }
                        lane.complete = true
                        stalledSince = nil
                    }
                }
                if Date().timeIntervalSince(since) > 20 { throw Failure.writer("the tracks are too far out of step to interleave") }
                usleep(500)
            }
        }

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else { throw Failure.writer(writer.error?.localizedDescription ?? "couldn't finish the file") }
        progress(1)
        return Outcome(notes: notes, hasVideo: !videoLanes.isEmpty, hasAudio: !audioLanes.isEmpty)
    }

    // MARK: - Lanes

    private func makeAudioLane(_ t: ForeignTrack, spec: ForeignCodecs.Audio, writer: AVAssetWriter) -> AudioLane? {
        func add(_ fd: CMAudioFormatDescription, decoder: AudioDecoder?, settings: [String: Any]? = nil) -> AudioLane? {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: fd)
            input.expectsMediaDataInRealTime = false
            if let lang = Self.languageCode(t) { input.languageCode = lang }
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            return AudioLane(track: t, input: input, format: fd, spec: spec, decoder: decoder)
        }
        if spec.passthrough, let fd = audioFormat(spec.asbd, cookie: spec.cookie, layoutTag: spec.layout, channels: spec.asbd.mChannelsPerFrame),
           let lane = add(fd, decoder: nil) {
            return lane
        }
        guard let decoder = AudioDecoder(input: spec.asbd, cookie: spec.cookie) else { return nil }
        let channels = decoder.output.mChannelsPerFrame
        let tag = decoder.layoutTag ?? Self.defaultLayout(channels)
        guard let fd = audioFormat(decoder.output, cookie: nil, layoutTag: tag, channels: channels) else { return nil }
        // Decoded audio is stored as ALAC: lossless, about half the size of PCM, and with no encoder priming.
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        let alac: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: decoder.output.mSampleRate,
            AVNumberOfChannelsKey: channels, AVEncoderBitDepthHintKey: 24,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
        ]
        // AVFoundation raises an exception (and the app with it) for ALAC outside 8 to 192 kHz: keep those as PCM.
        let lane = (channels <= 8 && (8000...192_000).contains(decoder.output.mSampleRate) ? add(fd, decoder: decoder, settings: alac) : nil) ?? add(fd, decoder: decoder)
        // Opus pre-skip, if the decoder doesn't already drop it.
        if spec.asbd.mFormatID == kAudioFormatOpus, !decoder.trimsPriming {
            lane?.delayFrames = Int64(t.codecPrivate.map { $0.count >= 12 ? Int($0[$0.startIndex + 10]) | Int($0[$0.startIndex + 11]) << 8 : 0 } ?? 0)
        } else if t.codecDelay > 0, !decoder.trimsPriming {
            // Matroska CodecDelay for other codecs (AAC priming in MKVs rewrapped from MP4).
            lane?.delayFrames = Int64((Double(t.codecDelay) / 1e9 * decoder.output.mSampleRate).rounded())
        }
        return lane
    }

    private func audioFormat(_ asbd: AudioStreamBasicDescription, cookie: Data?, layoutTag: AudioChannelLayoutTag?, channels: UInt32) -> CMAudioFormatDescription? {
        var asbd = asbd
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = layoutTag ?? Self.defaultLayout(channels)
        var fd: CMAudioFormatDescription?
        let status: OSStatus = withUnsafePointer(to: &layout) { lp in
            if let cookie {
                return cookie.withUnsafeBytes { raw in
                    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: lp,
                                                   magicCookieSize: raw.count, magicCookie: raw.baseAddress, extensions: nil, formatDescriptionOut: &fd)
                }
            }
            return CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: lp,
                                                  magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        }
        return status == noErr ? fd : nil
    }

    /// AVFoundation only takes three-letter codes; files can hold anything.
    private static func languageCode(_ t: ForeignTrack) -> String? {
        guard let c = t.language, c.utf8.count == 3, c.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
        return c
    }

    static func defaultLayout(_ channels: UInt32) -> AudioChannelLayoutTag {
        switch channels {
        case 1: kAudioChannelLayoutTag_Mono
        case 2: kAudioChannelLayoutTag_Stereo
        case 6: kAudioChannelLayoutTag_MPEG_5_1_A
        case 8: kAudioChannelLayoutTag_MPEG_7_1_C
        default: kAudioChannelLayoutTag_DiscreteInOrder | channels
        }
    }

    // MARK: - Packets → samples

    private func enqueueVideo(_ p: ForeignPacket, rel: Int64, lane: VideoLane) {
        let ts = lane.timescale
        for (i, frame) in p.frames.enumerated() {
            var ticks = Self.ticks(rel + Int64(i) * (lane.track.defaultDuration ?? 0), ts)
            if let ft = lane.frameTicks, let last = lane.lastTicks {
                // Undo the container's timestamp rounding (1 ms in most MKVs: 33, 67, 100… for 30 fps) by stepping a
                // whole number of exact frame durations from the previous frame. Only when that lands within the
                // rounding error, so genuinely drifting sources (screen recordings) keep their real timing.
                let k = (Double(ticks - last) / Double(ft)).rounded()
                let snapped = last + Int64(k) * ft
                if k != 0, abs(Double(snapped - ticks)) / Double(ts) <= 0.0011 { ticks = snapped }
            }
            lane.lastTicks = ticks
            let item = DTSRebuilder.Item(data: frame, pts: ticks, key: p.keyframe && i == 0)
            let ready = lane.reorder?.push(item) ?? [(item, ticks)]
            for (it, dts) in ready { appendVideo(it, dts: dts, lane: lane) }
        }
    }

    private func appendVideo(_ it: DTSRebuilder.Item, dts: Int64, lane: VideoLane) {
        let ts = lane.timescale
        let dur = lane.frameTicks ?? lane.defaultTicks
        guard let s = Self.sample(it.data, format: lane.format,
                                  pts: CMTime(value: it.pts, timescale: ts), dts: CMTime(value: dts, timescale: ts),
                                  duration: dur.map { CMTime(value: $0, timescale: ts) } ?? .invalid, keyframe: it.key)
        else { return }
        lane.queue.append(s)
    }

    private func enqueueAudio(_ p: ForeignPacket, rel: Int64, lane: AudioLane) throws {
        let rate = lane.rate
        if let decoder = lane.decoder {
            var pcm = Data()
            let id = lane.spec.asbd.mFormatID
            let isMPEG = id == kAudioFormatMPEGLayer1 || id == kAudioFormatMPEGLayer2 || id == kAudioFormatMPEGLayer3
            let packets = isMPEG ? p.frames.flatMap { f in
                let parts = MPEGAudio.split(f)
                return parts.isEmpty ? [f] : parts
            } : p.frames
            for f in packets { pcm.append(decoder.decode(f)) }
            if let pad = p.discardPadding, pad > 0 {
                let drop = Int(Double(pad) / 1e9 * rate) * Int(decoder.output.mBytesPerFrame)
                if drop > 0 { pcm.removeLast(min(drop, pcm.count)) }
            }
            try appendPCM(pcm, rel: p.continuous && lane.nextFrame != nil ? nil : rel, lane: lane)
            return
        }
        let scale = CMTimeScale(rate.rounded())
        let pts = CMTime(value: Self.ticks(rel, scale), timescale: scale)
        guard let s = Self.audioSample(p.frames, format: lane.format, pts: pts, asbd: lane.spec.asbd) else { return }
        lane.queue.append(s)
    }

    /// Places decoded audio on the timeline. It's written contiguously, but follows the container's timestamps
    /// whenever they move more than 10 ms away (recorders that drop or overlap audio), the way players do: gaps are
    /// filled with silence, overlaps trimmed. `rel` nil = continue where the last chunk ended (decoder tail).
    private func appendPCM(_ pcm: Data, rel: Int64?, lane: AudioLane) throws {
        guard let decoder = lane.decoder, !pcm.isEmpty else { return }
        var pcm = pcm
        let bpf = Int(decoder.output.mBytesPerFrame)
        let scale = CMTimeScale(lane.rate.rounded())
        let tolerance = Int64(lane.rate * 0.010)
        var start = rel.map { Self.ticks($0, scale) - lane.delayFrames } ?? lane.nextFrame ?? lane.firstFrame
        if let next = lane.nextFrame {
            let drift = start - next
            if abs(drift) <= tolerance {
                start = next
            } else if drift > 0 {
                try appendSilence(frames: drift, at: next, lane: lane, decoder: decoder)
            } else {
                let drop = Int(min(-drift, Int64(pcm.count / bpf)))
                pcm.removeFirst(drop * bpf)
                start = next
            }
        }
        if start < lane.firstFrame {
            let drop = Int(min(lane.firstFrame - start, Int64(pcm.count / bpf)))
            pcm.removeFirst(drop * bpf)
            start += Int64(drop)
        }
        guard !pcm.isEmpty else { return }
        lane.nextFrame = start + Int64(pcm.count / bpf)
        if let s = Self.audioSample([pcm], format: lane.format, pts: CMTime(value: start, timescale: scale), asbd: decoder.output) {
            lane.queue.append(s)
        }
    }

    private func appendSilence(frames: Int64, at start: Int64, lane: AudioLane, decoder: AudioDecoder) throws {
        // A damaged timestamp can ask for years of silence.
        guard Double(frames) / lane.rate <= Self.maxSilence else { throw Failure.writer("the audio timestamps jump by more than a day") }
        let scale = CMTimeScale(lane.rate.rounded())
        let second = Self.block([Data(count: Int(lane.rate) * Int(decoder.output.mBytesPerFrame))]) // shared by every buffer
        var position = start
        var remaining = frames
        while remaining > 0 {
            let n = min(remaining, Int64(lane.rate)) // at most a second per buffer
            if let second, let s = Self.pcmSample(second, frames: Int(n), format: lane.format, pts: CMTime(value: position, timescale: scale), asbd: decoder.output) {
                lane.queue.append(s)
            }
            position += n
            remaining -= n
        }
        lane.nextFrame = start + frames
    }

    private func enqueueText(_ p: ForeignPacket, rel: Int64, lane: TextLane) {
        let text = p.frames.map { ForeignCodecs.subtitleText($0, kind: lane.kind) }.joined(separator: "\n")
        let start = max(lane.appendedUntil, Double(rel) / 1e9)
        let end = Double(rel + (p.duration ?? 3_000_000_000)) / 1e9
        guard end > start + 0.01 else { return }
        if start > lane.appendedUntil + 0.001,
           let gap = TX3G.sample(text: "", start: Self.time(lane.appendedUntil), duration: Self.time(start - lane.appendedUntil), format: lane.format) {
            lane.queue.append(gap)
        }
        if let s = TX3G.sample(text: text, start: Self.time(start), duration: Self.time(end - start), format: lane.format) {
            lane.queue.append(s)
            lane.appendedUntil = end
        }
    }

    private func flush(videoLanes: [VideoLane], audioLanes: [AudioLane], textLanes: [TextLane], duration: Double?, mediaTime: Double) throws {
        for v in videoLanes {
            for (it, dts) in v.reorder?.flush() ?? [] { appendVideo(it, dts: dts, lane: v) }
        }
        for a in audioLanes {
            try drain(a)
        }
        let end = max(duration ?? 0, mediaTime)
        for s in textLanes where end > s.appendedUntil + 0.01 {
            if let gap = TX3G.sample(text: "", start: Self.time(s.appendedUntil), duration: Self.time(end - s.appendedUntil), format: s.format) {
                s.queue.append(gap)
                s.appendedUntil = end
            }
        }
    }

    /// Queues the last samples the decoder still holds.
    private func drain(_ lane: AudioLane) throws {
        guard let decoder = lane.decoder, !lane.drained else { return }
        lane.drained = true
        let tail = decoder.finish()
        if !tail.isEmpty { try appendPCM(tail, rel: nil, lane: lane) }
    }

    private static func countPackets(_ demuxer: ForeignDemuxer, isCancelled: () -> Bool) throws -> [Int: Int] {
        var counts: [Int: Int] = [:]
        while let p = try demuxer.nextPacket() {
            counts[p.track, default: 0] += 1
            if isCancelled() { throw Failure.cancelled }
        }
        return counts
    }

    // MARK: - Helpers

    private func describe(_ t: ForeignTrack) -> String {
        let kind = switch t.kind {
        case .video: "video track"
        case .audio: "audio track"
        case .subtitle: "subtitle track"
        case .other: "track"
        }
        if let name = t.name, !name.isEmpty { return "the \(kind) “\(name)”" }
        if let lang = t.language, let display = Locale.current.localizedString(forLanguageCode: lang) { return "the \(display) \(kind)" }
        return "a \(kind)"
    }

    static func ticks(_ ns: Int64, _ timescale: CMTimeScale) -> Int64 {
        let (q, r) = ns.quotientAndRemainder(dividingBy: 1_000_000_000)
        return q * Int64(timescale) + (r * Int64(timescale) + 500_000_000) / 1_000_000_000
    }

    /// Longest gap in the audio that's filled with silence, in seconds.
    static let maxSilence = 86_400.0

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1000) }

    static func block(_ parts: [Data]) -> CMBlockBuffer? {
        let total = parts.reduce(0) { $0 + $1.count }
        guard total > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: total, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        var offset = 0
        for part in parts where !part.isEmpty {
            let ok = part.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: offset, dataLength: raw.count) == noErr
            }
            guard ok else { return nil }
            offset += part.count
        }
        return block
    }

    static func sample(_ data: Data, format: CMFormatDescription, pts: CMTime, dts: CMTime, duration: CMTime, keyframe: Bool) -> CMSampleBuffer? {
        guard let block = block([data]) else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: dts)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if !keyframe, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    /// `frames` frames of interleaved PCM from the start of `block`, which isn't copied.
    static func pcmSample(_ block: CMBlockBuffer, frames: Int, format: CMAudioFormatDescription, pts: CMTime, asbd: AudioStreamBasicDescription) -> CMSampleBuffer? {
        var part: CMBlockBuffer?
        guard CMBlockBufferCreateWithBufferReference(allocator: nil, referenceBuffer: block, offsetToData: 0,
                                                     dataLength: frames * Int(asbd.mBytesPerFrame), flags: 0, blockBufferOut: &part) == noErr,
              let part else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: part, formatDescription: format,
                                                                   sampleCount: frames, presentationTimeStamp: pts,
                                                                   packetDescriptions: nil, sampleBufferOut: &sample) == noErr
        else { return nil }
        return sample
    }

    /// Compressed audio: one sample buffer holding each packet with its own packet description. PCM: one buffer of frames.
    static func audioSample(_ packets: [Data], format: CMAudioFormatDescription, pts: CMTime, asbd: AudioStreamBasicDescription) -> CMSampleBuffer? {
        guard let block = block(packets) else { return nil }
        var sample: CMSampleBuffer?
        if asbd.mFormatID == kAudioFormatLinearPCM {
            let frames = packets.reduce(0) { $0 + $1.count } / Int(max(1, asbd.mBytesPerFrame))
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                       sampleCount: frames, presentationTimeStamp: pts,
                                                                       packetDescriptions: nil, sampleBufferOut: &sample) == noErr
            else { return nil }
            return sample
        }
        var offset: Int64 = 0
        var descs: [AudioStreamPacketDescription] = packets.map { p in
            defer { offset += Int64(p.count) }
            let variable: UInt32 = asbd.mFramesPerPacket == 0 && asbd.mFormatID == kAudioFormatOpus ? UInt32(ForeignCodecs.opusSamples(p)) : 0
            return AudioStreamPacketDescription(mStartOffset: offset, mVariableFramesInPacket: variable, mDataByteSize: UInt32(p.count))
        }
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                   sampleCount: packets.count, presentationTimeStamp: pts,
                                                                   packetDescriptions: &descs, sampleBufferOut: &sample) == noErr
        else { return nil }
        return sample
    }
}

/// Rebuilds decode timestamps for streams stored in decode order with presentation timestamps only (Matroska).
///
/// With frames in decode order, the decode timestamps are the sorted presentation timestamps shifted back by the
/// stream's reorder delay. A small look-ahead window is enough because encoders reorder only a few frames.
final class DTSRebuilder {
    struct Item {
        var data: Data
        var pts: Int64
        var key: Bool
    }

    private var pending: [Item] = []
    private var sortedPTS: [Int64] = []
    private var delay: Int64?
    private var lastDTS: Int64?
    private let window = 16

    /// `delay`: the reorder delay measured up front, in the same ticks as the timestamps (nil = measure it here).
    init(delay: Int64? = nil) {
        self.delay = delay
    }

    func push(_ item: Item) -> [(Item, Int64)] {
        pending.append(item)
        let i = sortedPTS.firstIndex { $0 > item.pts } ?? sortedPTS.count
        sortedPTS.insert(item.pts, at: i)
        var out: [(Item, Int64)] = []
        while pending.count > window { out.append(pop()) }
        return out
    }

    func flush() -> [(Item, Int64)] {
        var out: [(Item, Int64)] = []
        while !pending.isEmpty { out.append(pop()) }
        return out
    }

    private func pop() -> (Item, Int64) {
        if delay == nil {
            // Largest amount any frame in the window would precede its own presentation time.
            delay = max(0, zip(sortedPTS, pending).map { $0 - $1.pts }.max() ?? 0)
        }
        let item = pending.removeFirst()
        var dts = min(sortedPTS.removeFirst() - (delay ?? 0), item.pts)
        if let last = lastDTS, dts <= last { dts = last + 1 }
        lastDTS = dts
        return (item, dts)
    }
}

/// Decodes one compressed audio stream to interleaved 32-bit float PCM with AudioConverter.
final class AudioDecoder {
    let input: AudioStreamBasicDescription
    let output: AudioStreamBasicDescription
    let layoutTag: AudioChannelLayoutTag?
    /// Whether the converter itself removes encoder priming (pre-skip) from its output.
    let trimsPriming: Bool
    private let converter: AudioConverterRef
    private var packet: Data?
    private let packetDesc = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    private var packetStorage: UnsafeMutableRawPointer?
    private var ended = false
    private static let noMoreInput: OSStatus = 0x6E6F_6D6F // 'nomo'

    init?(input: AudioStreamBasicDescription, cookie: Data?) {
        var inFormat = input
        let channels = max(1, input.mChannelsPerFrame)
        var out = AudioStreamBasicDescription(mSampleRate: input.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels,
                                              mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inFormat, &out, &conv) == noErr, let conv else { return nil }
        if let cookie, !cookie.isEmpty {
            let st = cookie.withUnsafeBytes { raw in
                AudioConverterSetProperty(conv, kAudioConverterDecompressionMagicCookie, UInt32(raw.count), raw.baseAddress!)
            }
            if st != noErr {
                AudioConverterDispose(conv)
                return nil
            }
        }
        converter = conv
        self.input = input
        // The cookie can change the real output channel count (e.g. Opus mapping families).
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var actual = out
        if AudioConverterGetProperty(conv, kAudioConverterCurrentOutputStreamDescription, &size, &actual) == noErr, actual.mChannelsPerFrame > 0 {
            out = actual
        }
        output = out
        var layoutSize: UInt32 = 0
        var tag: AudioChannelLayoutTag?
        if AudioConverterGetPropertyInfo(conv, kAudioConverterOutputChannelLayout, &layoutSize, nil) == noErr, layoutSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) {
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(layoutSize), alignment: 8)
            defer { raw.deallocate() }
            if AudioConverterGetProperty(conv, kAudioConverterOutputChannelLayout, &layoutSize, raw) == noErr {
                let l = raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee
                if l.mChannelLayoutTag != kAudioChannelLayoutTag_UseChannelDescriptions, l.mChannelLayoutTag != kAudioChannelLayoutTag_UseChannelBitmap {
                    tag = l.mChannelLayoutTag
                }
            }
        }
        layoutTag = tag
        var prime = AudioConverterPrimeInfo()
        var primeSize = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
        trimsPriming = AudioConverterGetProperty(conv, kAudioConverterPrimeInfo, &primeSize, &prime) == noErr && prime.leadingFrames > 0
    }

    deinit {
        AudioConverterDispose(converter)
        packetStorage?.deallocate()
        packetDesc.deallocate()
    }

    func decode(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        packet = data
        return pull()
    }

    /// Drains whatever the decoder still holds at end of stream.
    func finish() -> Data {
        ended = true
        packet = nil
        return pull()
    }

    private func pull() -> Data {
        var result = Data()
        let capacity: UInt32 = 8192
        let bytes = Int(capacity * output.mBytesPerFrame)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        defer { buffer.deallocate() }
        let me = Unmanaged.passUnretained(self).toOpaque()
        while true {
            var frames = capacity
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: output.mChannelsPerFrame,
                                                                                 mDataByteSize: UInt32(bytes), mData: buffer))
            let status = AudioConverterFillComplexBuffer(converter, { _, ioCount, ioData, outDesc, user in
                let me = Unmanaged<AudioDecoder>.fromOpaque(user!).takeUnretainedValue()
                return me.provide(ioCount, ioData, outDesc)
            }, me, &frames, &abl, nil)
            if frames > 0 { result.append(buffer.assumingMemoryBound(to: UInt8.self), count: Int(frames * output.mBytesPerFrame)) }
            if status != noErr || frames == 0 { break }
        }
        return result
    }

    private func provide(_ ioCount: UnsafeMutablePointer<UInt32>, _ ioData: UnsafeMutablePointer<AudioBufferList>,
                         _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        guard let data = packet else {
            ioCount.pointee = 0
            return ended ? noErr : Self.noMoreInput
        }
        packetStorage?.deallocate()
        let storage = UnsafeMutableRawPointer.allocate(byteCount: data.count, alignment: 16)
        data.copyBytes(to: storage.assumingMemoryBound(to: UInt8.self), count: data.count)
        packetStorage = storage
        packet = nil
        if input.mBytesPerPacket > 0 {
            // Constant-size packets (G.711): a run of packets, no descriptions.
            ioCount.pointee = UInt32(data.count) / input.mBytesPerPacket
            ioData.pointee.mNumberBuffers = 1
            ioData.pointee.mBuffers.mData = storage
            ioData.pointee.mBuffers.mDataByteSize = UInt32(data.count)
            ioData.pointee.mBuffers.mNumberChannels = input.mChannelsPerFrame
            outDesc?.pointee = nil
            return noErr
        }
        ioCount.pointee = 1
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = storage
        ioData.pointee.mBuffers.mDataByteSize = UInt32(data.count)
        ioData.pointee.mBuffers.mNumberChannels = output.mChannelsPerFrame
        packetDesc.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
        outDesc?.pointee = packetDesc
        return noErr
    }
}
