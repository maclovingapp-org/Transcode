import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import os

/// What happened during one encode pass.
public struct PassStats: Sendable {
    public var outputBytes: Int64
    public var frames: Int
    public var elapsed: Double
    public var encoderID: String?
    public var usedHardware: Bool?
}

/// Thread-safe first-error box.
final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _error: Error?
    var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
    func set(_ e: Error) { lock.lock(); if _error == nil { _error = e }; lock.unlock() }
}

/// Encodes / remuxes a movie or audio file according to a `TranscodePlan`.
/// All AVFoundation objects live on this instance's private queues.
final class MovieTranscoder: @unchecked Sendable {
    let asset: AVAsset
    let videoComposition: AVVideoComposition?
    let plan: TranscodePlan
    let outputURL: URL
    let control: JobControl
    let throttle: ProgressThrottle
    let framesInFlight: Int
    let passIndex: Int
    let passCount: Int
    let passOffset: Double
    let passWeight: Double
    private let log = Logger(subsystem: "com.transcode.core", category: "pipeline")

    private let workQueue = DispatchQueue(label: "transcode.work", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "transcode.video", qos: .userInitiated)
    private let errors = ErrorBox()
    private var meter = ThroughputMeter()
    private var lastMediaTime: Double = 0
    private let mediaLock = NSLock()

    // Resolved async inputs.
    private var tracks: [Int32: AVAssetTrack] = [:]
    private var formatDescriptions: [Int32: CMFormatDescription] = [:]
    private var metadata: [AVMetadataItem] = []
    private var burnInCues: [SubtitleCue] = []
    private var sidecarCues: [(SubtitleTrackInfo, [SubtitleCue])] = []

    // Results.
    private(set) var encoderID: String?
    private(set) var usedHardware: Bool?

    init(asset: AVAsset, videoComposition: AVVideoComposition? = nil, plan: TranscodePlan, outputURL: URL,
         control: JobControl, framesInFlight: Int, pass: Int = 1, passCount: Int = 1,
         passOffset: Double = 0, passWeight: Double = 1, progress: @escaping @Sendable (JobProgress) -> Void) {
        self.asset = asset
        self.videoComposition = videoComposition
        self.plan = plan
        self.outputURL = outputURL
        self.control = control
        self.framesInFlight = framesInFlight
        passIndex = pass
        self.passCount = passCount
        self.passOffset = passOffset
        self.passWeight = passWeight
        throttle = ProgressThrottle(sink: progress)
    }

    func run() async throws -> PassStats {
        try await loadInputs()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<PassStats, Error>) in
            workQueue.async {
                do { cont.resume(returning: try self.execute()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: - Async preparation

    private func loadInputs() async throws {
        var ids: [Int32] = []
        if let v = plan.video { ids.append(v.sourceTrackID) }
        ids += plan.audio.map(\.sourceTrackID)
        ids += plan.subtitles.passthroughTrackIDs
        for id in ids {
            guard let t = try await asset.loadTrack(withTrackID: id) else { continue }
            tracks[id] = t
            if let fd = try await t.load(.formatDescriptions).first { formatDescriptions[id] = fd }
        }
        if plan.preserveMetadata || plan.titleOverride != nil || plan.metadata != nil {
            metadata = await sanitizedMetadata()
        }
        // Sidecar files are in source time; an edited timeline needs them re-timed. Embedded tracks are read from
        // the (already edited) asset.
        let retime: ([SubtitleCue]) -> [SubtitleCue] = { [plan] cues in
            guard let edit = plan.edit, edit.usesComposition else { return cues }
            return edit.map(cues: cues)
        }
        if let b = plan.subtitles.burnIn {
            if let url = b.sidecarURL {
                burnInCues = retime((try? SubtitleParser.parse(url: url)) ?? [])
            } else {
                burnInCues = (try? await SubtitleParser.readEmbedded(asset: asset, trackID: b.trackID)) ?? []
            }
        }
        for sc in plan.subtitles.sidecars {
            if let url = sc.sidecarURL, let parsed = try? SubtitleParser.parse(url: url) {
                let cues = retime(parsed)
                if !cues.isEmpty { sidecarCues.append((sc, cues)) }
            }
        }
    }

    private func sanitizedMetadata() async -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        if plan.preserveMetadata, let all = try? await asset.load(.metadata) {
            for item in all {
                guard item.identifier != nil, let value = try? await item.load(.value), !(value is NSNull) else { continue }
                // Skip artwork-sized blobs that break some players and chapter pseudo-items.
                if let data = value as? Data, data.count > 8_000_000 { continue }
                items.append(item)
            }
        }
        if let title = plan.titleOverride, !title.isEmpty {
            items.removeAll { $0.commonKey == .commonKeyTitle }
            let t = AVMutableMetadataItem()
            t.identifier = .commonIdentifierTitle
            t.value = title as NSString
            t.extendedLanguageTag = "und"
            items.append(t)
        }
        if let m = plan.metadata, !m.isEmpty {
            // The user's values replace the source's for the same fields.
            var replaced: Set<AVMetadataKey> = []
            if m.artist != nil { replaced.insert(.commonKeyArtist) }
            if m.album != nil { replaced.insert(.commonKeyAlbumName) }
            if m.artwork != nil { replaced.insert(.commonKeyArtwork) }
            items.removeAll { $0.commonKey.map(replaced.contains) == true }
            items += MetadataWriter.items(m, container: plan.container)
        }
        return items
    }

    // MARK: - Synchronous pipeline (runs on workQueue)

    private func execute() throws -> PassStats {
        guard let fileType = plan.container.avFileType else {
            throw TranscodeError.invalidSettings("\(plan.container.displayName) isn't a movie or audio container")
        }
        try? FileManager.default.removeItem(at: outputURL)
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
        } catch {
            throw TranscodeError.writerFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = plan.fastStart
        if !metadata.isEmpty { writer.metadata = metadata }

        // Time range.
        var sessionStart = CMTime.zero
        if plan.trimStart != nil || plan.trimEnd != nil {
            var start = CMTime(seconds: plan.trimStart ?? 0, preferredTimescale: 600)
            if plan.video?.mode == .copy, let id = plan.video?.sourceTrackID, let track = tracks[id], !plan.preciseTrim {
                start = snapToSyncSample(track: track, time: start)
            }
            let end = CMTime(seconds: plan.trimEnd ?? plan.duration, preferredTimescale: 600)
            reader.timeRange = CMTimeRange(start: start, end: end)
            sessionStart = start
        }
        let total = max(0.001, plan.outputDuration)
        let startSeconds = sessionStart.seconds

        var group: [() -> Void] = [] // deferred feeder starts
        let done = DispatchGroup()
        var encoder: VideoEncoder?
        var videoInput: AVAssetWriterInput?
        var videoOutput: AVAssetReaderOutput?
        var processor: FrameProcessor?

        // Video reader output.
        if let vp = plan.video, let track = tracks[vp.sourceTrackID] {
            if vp.mode == .copy {
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                guard reader.canAdd(out) else { throw TranscodeError.readerFailed("video track can't be copied") }
                reader.add(out)
                videoOutput = out
            } else {
                let settings: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: vp.readerPixelFormat,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ]
                let out: AVAssetReaderOutput
                if let vc = videoComposition {
                    let o = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: settings)
                    o.videoComposition = vc
                    out = o
                } else {
                    out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
                }
                out.alwaysCopiesSampleData = false
                guard reader.canAdd(out) else { throw TranscodeError.readerFailed("video track can't be decoded") }
                reader.add(out)
                videoOutput = out
                let enc = try VideoEncoder(config: encoderConfig(vp))
                encoder = enc
                encoderID = enc.effectiveEncoderID
                usedHardware = enc.usingHardware
                if let p = vp.processing {
                    processor = FrameProcessor(plan: p, outputFormat: vp.encoderPixelFormat,
                                               outputTags: vp.colorTags ?? .bt709, pool: enc.pixelBufferPool)
                }
            }
        }

        // Audio reader outputs.
        var audioOutputs: [(AudioTrackPlan, AVAssetReaderOutput)] = []
        let speedChanged = plan.edit.map { $0.usesComposition && abs($0.speed - 1) > 0.001 } ?? false
        let audioFades = plan.edit?.hasFades == true
        for ap in plan.audio {
            guard let track = tracks[ap.sourceTrackID] else { continue }
            let settings: [String: Any]? = ap.mode == .copy ? nil : AudioPipeline.readerSettings(channels: ap.channels, sampleRate: ap.sampleRate)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            if speedChanged { out.audioTimePitchAlgorithm = .spectral } // keep voices at their natural pitch
            out.alwaysCopiesSampleData = ap.gainDB != 0 || ap.normalization != .none || audioFades || ap.isolateVoice
            if reader.canAdd(out) {
                reader.add(out)
                audioOutputs.append((ap, out))
            }
        }

        // Subtitle passthrough outputs.
        var subtitleOutputs: [(Int32, AVAssetReaderOutput)] = []
        for id in plan.subtitles.passthroughTrackIDs {
            guard let track = tracks[id] else { continue }
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            if reader.canAdd(out) {
                reader.add(out)
                subtitleOutputs.append((id, out))
            }
        }

        // Normalisation pre-pass (audio only, cheap).
        var gains: [Int32: Float] = [:]
        for (ap, _) in audioOutputs where ap.mode == .encode {
            var g = Float(pow(10, ap.gainDB / 20))
            if ap.normalization != .none, let track = tracks[ap.sourceTrackID] {
                g *= try AudioPipeline.normalizationGain(asset: asset, track: track, mode: ap.normalization,
                                                         timeRange: reader.timeRange.duration.isValid && reader.timeRange.duration > .zero ? reader.timeRange : nil,
                                                         control: control)
            }
            gains[ap.sourceTrackID] = g
        }

        guard reader.startReading() else {
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "couldn't start reading")
        }

        let subtitleRenderer: SubtitleRenderer? = {
            guard let p = plan.video?.processing, p.burnInSubtitles, !burnInCues.isEmpty else { return nil }
            return SubtitleRenderer(cues: burnInCues, style: plan.subtitles.style, width: p.outputWidth, height: p.outputHeight)
        }()

        // Frame producer state (touched only on videoQueue after priming).
        var stages: [FrameStage] = []
        if let vp = plan.video, vp.mode == .encode {
            let (w, h) = (vp.sourceWidth, vp.sourceHeight)
            if vp.temporalDenoise > 0 { stages.append(try DenoiseStage(width: w, height: h, strength: vp.temporalDenoise)) }
            if let fps = vp.interpolateToFPS { stages.append(try InterpolationStage(width: w, height: h, targetFPS: fps)) }
            if vp.upscale > 1 { stages.append(try UpscaleStage(width: w, height: h, scale: vp.upscale)) }
        }
        let producer = FrameProducer(
            output: videoOutput, encoder: encoder, processor: processor, subtitles: subtitleRenderer,
            frameRate: plan.video?.frameRate ?? .source, sessionStart: startSeconds,
            chapterStarts: plan.video?.keyframesAtChapters == true ? plan.chapters.map(\.start).filter { $0 > 0 } : [],
            control: control, reader: reader
        ) { [weak self] seconds in
            guard let self else { return }
            self.mediaLock.lock()
            self.meter.frames += 1
            self.lastMediaTime = max(self.lastMediaTime, seconds - startSeconds)
            self.mediaLock.unlock()
            self.reportProgress(total: total)
        }

        producer.stages = stages

        // Prime the encoder: the writer needs the first encoded sample's format description.
        if let vp = plan.video {
            if vp.mode == .copy {
                let fd = formatDescriptions[vp.sourceTrackID]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fd)
                input.transform = vp.writeTransform
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else { throw TranscodeError.writerFailed("the \(plan.container.displayName) container can't hold this video stream") }
                writer.add(input)
                videoInput = input
            } else if let encoder {
                try videoQueue.sync { try producer.prime() }
                guard let first = try encoder.peekFormat() else {
                    throw TranscodeError.readerFailed("the video track has no decodable frames")
                }
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: first)
                input.transform = vp.writeTransform
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else { throw TranscodeError.writerFailed("the \(plan.container.displayName) container can't hold \(vp.codec.displayName)") }
                writer.add(input)
                videoInput = input
            }
        }

        // Audio inputs.
        var audioInputs: [AVAssetWriterInput] = []
        for (ap, out) in audioOutputs {
            let input: AVAssetWriterInput
            if ap.mode == .copy {
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formatDescriptions[ap.sourceTrackID])
            } else {
                guard let s = AudioPipeline.acceptedSettings(writer: writer, plan: ap, container: plan.container) else {
                    throw TranscodeError.invalidSettings("\(ap.codec.displayName) can't be written into \(plan.container.displayName)")
                }
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: s)
            }
            input.expectsMediaDataInRealTime = false
            if let lang = ap.languageCode, !lang.isEmpty, lang != "und" { input.languageCode = lang }
            guard writer.canAdd(input) else { continue }
            writer.add(input)
            audioInputs.append(input)
            let gain = gains[ap.sourceTrackID] ?? 1
            let fade: EditPlan? = ap.mode == .encode && audioFades ? plan.edit : nil
            let isolation = ap.mode == .encode && ap.isolateVoice && VoiceIsolator.isAvailable
                ? try? VoiceIsolationTransform(sampleRate: Double(ap.sampleRate), channels: ap.channels) : nil
            let q = DispatchQueue(label: "transcode.audio.\(ap.sourceTrackID)", qos: .userInitiated)
            let isPrimary = plan.video == nil && audioInputs.count == 1
            done.enter()
            group.append { [weak self] in
                self?.feed(input: input, queue: q, done: done, reader: reader) {
                    var next: CMSampleBuffer?
                    if let isolation {
                        // The isolator holds back its latency, so keep pulling until it emits something.
                        while true {
                            let raw = out.copyNextSampleBuffer()
                            if let processed = try? isolation.process(raw) { next = processed; break }
                            if raw == nil { break }
                        }
                    } else {
                        next = out.copyNextSampleBuffer()
                    }
                    guard let s = next else { return nil }
                    if isPrimary, let self {
                        let t = CMSampleBufferGetPresentationTimeStamp(s).seconds - startSeconds
                        self.mediaLock.lock()
                        self.lastMediaTime = max(self.lastMediaTime, t)
                        self.mediaLock.unlock()
                        self.reportProgress(total: total)
                    }
                    let gained = gain != 1 ? AudioPipeline.applyGain(s, gain: gain) : s
                    if let fade { AudioPipeline.applyFade(gained, plan: fade, sessionStart: startSeconds) }
                    return gained
                }
            }
        }
        if audioInputs.count > 1 {
            let g = AVAssetWriterInputGroup(inputs: audioInputs, defaultInput: audioInputs.first)
            if writer.canAdd(g) { writer.add(g) }
        }

        // Subtitle passthrough inputs.
        for (id, out) in subtitleOutputs {
            let fd = formatDescriptions[id]
            let mediaType: AVMediaType = fd.map { CMFormatDescriptionGetMediaType($0) == kCMMediaType_Text ? .text : .subtitle } ?? .subtitle
            let input = AVAssetWriterInput(mediaType: mediaType, outputSettings: nil, sourceFormatHint: fd)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { log.notice("subtitle track \(id) not supported in container"); continue }
            writer.add(input)
            let q = DispatchQueue(label: "transcode.sub.\(id)")
            done.enter()
            group.append { [weak self] in
                self?.feed(input: input, queue: q, done: done, reader: reader) { out.copyNextSampleBuffer() }
            }
        }

        // Sidecar soft subtitles → tx3g.
        let (frameW, frameH) = (plan.video?.processing?.outputWidth ?? plan.video?.width ?? 1920,
                                plan.video?.processing?.outputHeight ?? plan.video?.height ?? 1080)
        for (info, cues) in sidecarCues where plan.video != nil {
            guard let fd = TX3G.formatDescription(width: frameW, height: max(60, frameH / 6)) else { continue }
            let shifted = cues.map { SubtitleCue(start: $0.start - sessionStart.seconds, end: $0.end - sessionStart.seconds, text: $0.text) }
                .filter { $0.end > 0 }
            var samples = TX3G.samples(for: shifted, duration: total, offset: sessionStart.seconds, format: fd)
            let input = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: fd)
            input.expectsMediaDataInRealTime = false
            if let lang = info.languageCode { input.languageCode = lang }
            guard writer.canAdd(input) else { continue }
            writer.add(input)
            let q = DispatchQueue(label: "transcode.sidecar")
            done.enter()
            group.append { [weak self] in
                self?.feed(input: input, queue: q, done: done, reader: nil) {
                    samples.isEmpty ? nil : samples.removeFirst()
                }
            }
        }

        // Chapters.
        if !plan.chapters.isEmpty, let fd = ChapterWriter.formatDescription() {
            var samples = ChapterWriter.samples(plan.chapters, offset: sessionStart.seconds, outputDuration: total,
                                                sessionStart: sessionStart.seconds, format: fd)
            let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: fd)
            input.expectsMediaDataInRealTime = false
            input.marksOutputTrackAsEnabled = false
            if !samples.isEmpty, writer.canAdd(input) {
                writer.add(input)
                let anchor = videoInput ?? audioInputs.first
                if let anchor, anchor.canAddTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue) {
                    anchor.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                }
                let q = DispatchQueue(label: "transcode.chapters")
                done.enter()
                group.append { [weak self] in
                    self?.feed(input: input, queue: q, done: done, reader: nil) {
                        samples.isEmpty ? nil : samples.removeFirst()
                    }
                }
            }
        }

        guard writer.startWriting() else {
            reader.cancelReading()
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "couldn't start writing")
        }
        writer.startSession(atSourceTime: sessionStart)

        // Video feeder.
        if let videoInput, let videoOutput {
            done.enter()
            if let encoder {
                startEncodedVideoFeeder(input: videoInput, encoder: encoder, producer: producer, done: done)
            } else {
                feed(input: videoInput, queue: videoQueue, done: done, reader: reader) { [weak self] in
                    guard let s = videoOutput.copyNextSampleBuffer() else { return nil }
                    if let self {
                        let t = CMSampleBufferGetPresentationTimeStamp(s).seconds - startSeconds
                        self.mediaLock.lock()
                        self.meter.frames += 1
                        self.lastMediaTime = max(self.lastMediaTime, t)
                        self.mediaLock.unlock()
                        self.reportProgress(total: total)
                    }
                    return s
                }
            }
        }
        group.forEach { $0() }

        done.wait()

        if control.isCancelled || errors.error != nil {
            reader.cancelReading()
            writer.cancelWriting()
            AtomicOutput.discard(partial: outputURL)
            if control.isCancelled { throw TranscodeError.cancelled }
            throw errors.error!
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "read error")
        }
        if plan.trimEnd != nil {
            writer.endSession(atSourceTime: CMTime(seconds: plan.trimEnd!, preferredTimescale: 600))
        } else if speedChanged {
            // Now and then the time stretcher hands back about 0.1 s of extra sound after the last frame.
            writer.endSession(atSourceTime: sessionStart + CMTime(seconds: plan.outputDuration, preferredTimescale: 90_000))
        }
        throttle.report(force: true) {
            var p = self.currentProgress(total: total)
            p.phase = .finalizing
            return p
        }
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
        return PassStats(outputBytes: fileSize(outputURL), frames: meter.frames, elapsed: meter.elapsed,
                         encoderID: encoderID, usedHardware: usedHardware)
    }

    private func encoderConfig(_ vp: VideoPlan) -> VideoEncoderConfig {
        let src = tracks[vp.sourceTrackID].flatMap { formatDescriptions[$0.trackID] }
        let ext = src.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        let preserveHDR = vp.colorTags?.isHDR == true && !vp.toneMap
        return VideoEncoderConfig(
            codec: vp.codec, width: vp.width, height: vp.height, pixelFormat: vp.encoderPixelFormat,
            encoderID: vp.encoderID, requireHardware: vp.requireHardware, rate: vp.rate, profile: vp.profile,
            tenBit: vp.tenBit, chroma422: vp.chroma422, entropy: vp.entropy, keyframeInterval: vp.keyframeInterval,
            expectedFPS: vp.expectedFPS, allowFrameReordering: vp.allowFrameReordering, allIntra: vp.allIntra,
            prioritizeSpeed: vp.prioritizeSpeed, powerEfficient: control.prefersPowerEfficiency,
            colorPrimaries: vp.colorTags?.primaries, transferFunction: vp.colorTags?.transfer, yCbCrMatrix: vp.colorTags?.matrix,
            masteringDisplay: preserveHDR ? ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String] as? Data : nil,
            contentLightLevel: preserveHDR ? ext[kCMFormatDescriptionExtension_ContentLightLevelInfo as String] as? Data : nil,
            preserveDynamicHDR: vp.preserveDynamicHDR, maxFrameDelay: max(4, framesInFlight * 2),
            expectedDuration: plan.outputDuration)
    }

    private func startEncodedVideoFeeder(input: AVAssetWriterInput, encoder: VideoEncoder, producer: FrameProducer, done: DispatchGroup) {
        EncodedVideoFeeder(input: input, queue: videoQueue, encoder: encoder, producer: producer, done: done,
                           control: control, errors: errors).start()
    }

    /// Generic pull feeder for one writer input.
    private func feed(input: AVAssetWriterInput, queue: DispatchQueue, done: DispatchGroup, reader: AVAssetReader?,
                      next: @escaping () -> CMSampleBuffer?) {
        InputFeeder(input: input, queue: queue, done: done, control: control, errors: errors, reader: reader, next: next).start()
    }

    private func currentProgress(total: Double) -> JobProgress {
        mediaLock.lock()
        let t = lastMediaTime
        let m = meter
        mediaLock.unlock()
        return m.progress(mediaDone: t, mediaTotal: total, bytes: fileSize(outputURL), pass: passIndex,
                          passCount: passCount, passOffset: passOffset, passWeight: passWeight)
    }

    private func reportProgress(total: Double) {
        throttle.report { self.currentProgress(total: total) }
    }

    private func snapToSyncSample(track: AVAssetTrack, time: CMTime) -> CMTime {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: time) else { return time }
        var guardCount = 0
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue && guardCount < 10_000 {
            if cursor.stepInDecodeOrder(byCount: -1) != -1 { break }
            guardCount += 1
        }
        return min(time, cursor.presentationTimeStamp)
    }
}

/// A step between decoding and the Core Image pass (AI denoise, interpolation, upscaling). It may hold frames
/// back (look-ahead) or emit extra ones (interpolation); times are presentation timestamps.
protocol FrameStage: AnyObject {
    func push(_ buffer: CVPixelBuffer, at time: CMTime) throws -> [(CVPixelBuffer, CMTime)]
    func flush() throws -> [(CVPixelBuffer, CMTime)]
}

/// Reads decoded frames, applies frame-rate rules and the processor, and submits them to the encoder.
final class FrameProducer: @unchecked Sendable {
    let output: AVAssetReaderOutput?
    let encoder: VideoEncoder?
    let processor: FrameProcessor?
    var stages: [FrameStage] = []
    let subtitles: SubtitleRenderer?
    let frameRate: FrameRateRule
    let sessionStart: Double
    var chapterStarts: [Double]
    let control: JobControl
    let reader: AVAssetReader
    let onFrame: @Sendable (Double) -> Void

    private(set) var readerDone = false
    private var lastKept: Double?
    private var held: (CVPixelBuffer, CMTime)?
    private var nextTick: Double = 0
    private var outIndex: Int64 = 0

    init(output: AVAssetReaderOutput?, encoder: VideoEncoder?, processor: FrameProcessor?, subtitles: SubtitleRenderer?,
         frameRate: FrameRateRule, sessionStart: Double, chapterStarts: [Double], control: JobControl,
         reader: AVAssetReader, onFrame: @escaping @Sendable (Double) -> Void) {
        self.output = output
        self.encoder = encoder
        self.processor = processor
        self.subtitles = subtitles
        self.frameRate = frameRate
        self.sessionStart = sessionStart
        self.chapterStarts = chapterStarts.sorted()
        self.control = control
        self.reader = reader
        self.onFrame = onFrame
        nextTick = sessionStart
    }

    /// Reads until the encoder has emitted its first sample (or the source is exhausted).
    func prime() throws {
        while let encoder, !encoder.hasOutput {
            if readerDone {
                try encoder.finish()
                return
            }
            try produceOne()
            if !encoder.hasOutput { encoder.waitForOutput(timeout: 0.01) }
        }
    }

    func produceUntilOutput() throws {
        guard let encoder else { return }
        while !encoder.hasOutput && !readerDone {
            try produceOne()
        }
        if !encoder.hasOutput && !readerDone { encoder.waitForOutput() }
    }

    private func produceOne() throws {
        guard let output, !readerDone else { return }
        try control.checkpoint()
        guard let sample = output.copyNextSampleBuffer() else {
            if reader.status == .failed {
                throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "decode error")
            }
            for (pb, pts) in try flushStages(from: 0) { try handle(pb, pts: pts, duration: lastDuration) }
            try drainHeld(until: nil)
            readerDone = true
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        var dur = CMSampleBufferGetDuration(sample)
        if !dur.isValid || dur <= .zero { dur = CMTime(value: 1, timescale: CMTimeScale(max(1, 30))) }
        if stages.isEmpty {
            try handle(pb, pts: pts, duration: dur)
            return
        }
        lastDuration = dur
        var frames = [(pb, pts)]
        for stage in stages { frames = try frames.flatMap { try stage.push($0.0, at: $0.1) } }
        for (i, f) in frames.enumerated() {
            // Stages that add frames (interpolation) shorten each frame's duration accordingly.
            let next = i + 1 < frames.count ? frames[i + 1].1 : nil
            try handle(f.0, pts: f.1, duration: next.map { $0 - f.1 } ?? dur)
        }
    }

    private var lastDuration = CMTime(value: 1, timescale: 30)

    /// Drains stages in order: each one's leftovers still pass through the stages after it.
    private func flushStages(from index: Int) throws -> [(CVPixelBuffer, CMTime)] {
        guard index < stages.count else { return [] }
        var out: [(CVPixelBuffer, CMTime)] = []
        for (pb, t) in try stages[index].flush() {
            var frames = [(pb, t)]
            for stage in stages[(index + 1)...] { frames = try frames.flatMap { try stage.push($0.0, at: $0.1) } }
            out += frames
        }
        return out + (try flushStages(from: index + 1))
    }

    private func handle(_ pb: CVPixelBuffer, pts: CMTime, duration dur: CMTime) throws {
        switch frameRate.mode {
        case .source:
            try encode(pb, pts: pts, duration: dur)
        case .peak:
            let minGap = 1 / max(1, frameRate.fps) - 0.002
            if let last = lastKept, pts.seconds - last < minGap { return }
            lastKept = pts.seconds
            try encode(pb, pts: pts, duration: CMTime(seconds: max(dur.seconds, 1 / frameRate.fps), preferredTimescale: 90_000))
        case .constant:
            try drainHeld(until: pts.seconds)
            held = (pb, pts)
        }
    }

    /// Constant frame rate: emits the held frame on every tick before `until`.
    private func drainHeld(until: Double?) throws {
        guard frameRate.mode == .constant, let (pb, _) = held else { return }
        let step = 1 / max(1, frameRate.fps)
        let limit = until ?? (nextTick + step) // at EOF emit the held frame once more
        while nextTick < limit - 1e-6 {
            let t = CMTime(seconds: nextTick, preferredTimescale: 90_000)
            try encode(pb, pts: t, duration: CMTime(seconds: step, preferredTimescale: 90_000))
            outIndex += 1
            nextTick = sessionStart + Double(outIndex) * step
        }
    }

    private func encode(_ pb: CVPixelBuffer, pts: CMTime, duration: CMTime) throws {
        guard let encoder else { return }
        let seconds = pts.seconds
        var force = false
        while let c = chapterStarts.first, seconds + 1e-3 >= c {
            chapterStarts.removeFirst()
            force = true
        }
        let buffer: CVPixelBuffer
        if let processor {
            buffer = try processor.process(pb, overlay: subtitles?.overlay(at: seconds), time: seconds - sessionStart)
        } else {
            buffer = pb
        }
        try encoder.encode(buffer, pts: pts, duration: duration, forceKeyframe: force)
        onFrame(seconds)
    }
}

extension VideoEncoder {
    /// Format description of the first queued output, without dequeuing it.
    func peekFormat() throws -> CMFormatDescription? {
        guard let s = try peekOutput() else { return nil }
        return CMSampleBufferGetFormatDescription(s)
    }
}

/// Pulls samples from a closure into one writer input on its own queue.
final class InputFeeder: @unchecked Sendable {
    let input: AVAssetWriterInput
    let queue: DispatchQueue
    let done: DispatchGroup
    let control: JobControl
    let errors: ErrorBox
    let reader: AVAssetReader?
    let next: () -> CMSampleBuffer?
    private var finished = false

    init(input: AVAssetWriterInput, queue: DispatchQueue, done: DispatchGroup, control: JobControl, errors: ErrorBox,
         reader: AVAssetReader?, next: @escaping () -> CMSampleBuffer?) {
        self.input = input
        self.queue = queue
        self.done = done
        self.control = control
        self.errors = errors
        self.reader = reader
        self.next = next
    }

    func start() {
        input.requestMediaDataWhenReady(on: queue) { [self] in pump() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        input.markAsFinished()
        done.leave()
    }

    private func pump() {
        guard !finished else { return }
        while input.isReadyForMoreMediaData {
            if control.isCancelled || errors.error != nil { finish(); return }
            do { try control.checkpoint() } catch { finish(); return }
            guard let s = next() else {
                if let reader, reader.status == .failed {
                    errors.set(TranscodeError.readerFailed(reader.error?.localizedDescription ?? "read error"))
                }
                finish(); return
            }
            if !input.append(s) {
                errors.set(TranscodeError.writerFailed("append failed"))
                finish(); return
            }
        }
    }
}

/// Feeds encoder output into the video writer input, producing frames on demand.
final class EncodedVideoFeeder: @unchecked Sendable {
    let input: AVAssetWriterInput
    let queue: DispatchQueue
    let encoder: VideoEncoder
    let producer: FrameProducer
    let done: DispatchGroup
    let control: JobControl
    let errors: ErrorBox
    private var finished = false
    private var flushed = false

    init(input: AVAssetWriterInput, queue: DispatchQueue, encoder: VideoEncoder, producer: FrameProducer,
         done: DispatchGroup, control: JobControl, errors: ErrorBox) {
        self.input = input
        self.queue = queue
        self.encoder = encoder
        self.producer = producer
        self.done = done
        self.control = control
        self.errors = errors
    }

    func start() {
        input.requestMediaDataWhenReady(on: queue) { [self] in pump() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        input.markAsFinished()
        done.leave()
    }

    private func pump() {
        guard !finished else { return }
        do {
            while input.isReadyForMoreMediaData {
                if control.isCancelled || errors.error != nil { finish(); return }
                if let s = try encoder.nextOutput() {
                    if !input.append(s) {
                        errors.set(TranscodeError.writerFailed("video append failed"))
                        finish(); return
                    }
                    continue
                }
                if producer.readerDone {
                    if !flushed {
                        try encoder.finish()
                        flushed = true
                        continue
                    }
                    finish(); return
                }
                try producer.produceUntilOutput()
            }
        } catch {
            errors.set(error)
            finish()
        }
    }
}
