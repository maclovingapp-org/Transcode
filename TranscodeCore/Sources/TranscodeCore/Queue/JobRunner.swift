import AVFoundation
import Foundation

/// Everything needed to run one job. Codable so the queue survives relaunch.
public struct JobRequest: Codable, Sendable, Hashable, Identifiable {
    public var id: JobID
    public var sources: [URL]
    public var sidecars: [URL]
    public var preset: Preset
    public var overrides: JobOverrides
    public var destination: OutputDestination
    public var allowSoftware: Bool
    public var forceSoftware: Bool

    public init(id: JobID = JobID(), sources: [URL], sidecars: [URL] = [], preset: Preset, overrides: JobOverrides = JobOverrides(),
                destination: OutputDestination, allowSoftware: Bool = false, forceSoftware: Bool = false) {
        self.id = id
        self.sources = sources
        self.sidecars = sidecars
        self.preset = preset
        self.overrides = overrides
        self.destination = destination
        self.allowSoftware = allowSoftware
        self.forceSoftware = forceSoftware
    }

    public var primarySource: URL { sources[0] }
    public var isMerge: Bool { sources.count > 1 && (preset.settings.kind == .video || preset.settings.kind == .audio) }
    public var displayName: String {
        sources.count > 1 ? "\(sources[0].deletingPathExtension().lastPathComponent) + \(sources.count - 1) more"
            : sources[0].lastPathComponent
    }
}

public enum JobRunner {
    public static func run(
        _ req: JobRequest,
        capabilities caps: Capabilities,
        control: JobControl,
        sizeCorrection: SizeCorrectionStore? = nil,
        logDirectory: URL = TranscodeLog.logsDirectory,
        progress: @escaping @Sendable (JobProgress) -> Void
    ) async throws -> JobResult {
        let log = JobLog(jobID: req.id, name: req.primarySource.deletingPathExtension().lastPathComponent, directory: logDirectory)
        let started = ProcessInfo.processInfo.systemUptime
        log.write("Job \(req.id) · preset “\(req.preset.name)” (\(req.preset.id))")
        log.write("Sources: \(req.sources.map(\.path).joined(separator: ", "))")
        log.write("Machine: \(caps.chipName), \(caps.memoryGB) GB, \(caps.osVersion)")
        progress(JobProgress(phase: .analyzing))
        do {
            let result = try await runInner(req, caps: caps, control: control, sizeCorrection: sizeCorrection, log: log,
                                            started: started, progress: progress)
            log.write("Done → \(result.outputURL.path) · \(result.outputBytes) bytes · \(String(format: "%.2f", result.elapsed)) s · ×\(String(format: "%.1f", result.speedMultiple)) realtime")
            var r = result
            r.logURL = log.url
            return r
        } catch {
            log.write("Failed: \(error)")
            throw error
        }
    }

    private static func runInner(_ req: JobRequest, caps: Capabilities, control: JobControl, sizeCorrection: SizeCorrectionStore?,
                                 log: JobLog, started: TimeInterval, progress: @escaping @Sendable (JobProgress) -> Void) async throws -> JobResult {
        let settings = req.preset.settings.applying(req.overrides)
        let primary = req.primarySource
        // What AVFoundation reads: the source itself, or its prepared QuickTime copy for MKV/WebM. Naming, the output
        // folder and "replace original" always use the real source.
        // The copies stay in the cache until this job is done with them.
        let lease = ForeignMedia.Lease(req.sources)
        defer { lease.release() }
        let media: URL
        do {
            media = settings.kind == .image || settings.kind == .pdf ? primary
                : try await control.cancelling { try await ForeignMedia.readableURL(for: primary) }
        } catch let reason as UnsupportedReason {
            throw TranscodeError.unsupported(reason)
        }
        let base = primary.deletingPathExtension().lastPathComponent
        let folder = req.destination.replaceOriginal ? primary.deletingLastPathComponent() : req.destination.folder
        try AtomicOutput.checkWritable(folder)

        // Several sources (merge, PDF) have no single original to replace: they're saved under the usual name.
        let replaces = req.destination.replaceOriginal && req.sources.count == 1

        func desiredURL(ext: String, width: Int? = nil, height: Int? = nil, codec: String? = nil) -> URL {
            let name = NamingTemplate.render(replaces ? "{name}.transcode-new" : req.destination.template,
                                             .init(name: base, preset: req.preset.name, width: width, height: height, codec: codec))
            return NamingTemplate.uniqueURL(folder: folder, base: name, ext: ext, avoid: primary)
        }

        func finish(partial: URL, desired: URL, bytes: Int64, mediaDuration: Double, stats: PassStats?, passes: Int,
                    target: Int64?, summaryPrefix: String) throws -> JobResult {
            try control.checkpoint()
            var final = try AtomicOutput.commit(partial: partial, to: desired, source: primary)
            var keptOriginal = false
            if replaces {
                do {
                    final = try AtomicOutput.replaceOriginal(source: primary, with: final)
                    log.write("Original moved to the Trash")
                } catch {
                    // Some disks (network shares) have no Trash. Keep both files rather than failing a finished conversion.
                    keptOriginal = true
                    log.write("Original kept, it couldn't be moved to the Trash: \(error.localizedDescription)")
                    let name = NamingTemplate.render(req.destination.template, .init(name: base, preset: req.preset.name))
                    final = try AtomicOutput.commit(partial: final, to: NamingTemplate.uniqueURL(folder: folder, base: name, ext: desired.pathExtension, avoid: primary), source: primary)
                }
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let sourceBytes = req.sources.reduce(Int64(0)) { $0 + fileSize($1) }
            var summary = summaryPrefix
            if let target {
                let mb = String(format: "%.1f MB", Double(bytes) / 1_000_000)
                let tmb = formatMB(target)
                summary = bytes <= target ? "Landed at \(mb) — under your \(tmb) target." : "Landed at \(mb), just over your \(tmb) target."
            } else if sourceBytes > 0 && !replaces {
                let ratio = Double(bytes) / Double(sourceBytes)
                let pct = Int((abs(1 - ratio) * 100).rounded())
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                summary = ratio <= 1 ? "\(size) · \(pct)% smaller" : "\(size) · \(pct)% larger"
            }
            if keptOriginal { summary = [summary, "original kept, it couldn't be moved to the Trash"].filter { !$0.isEmpty }.joined(separator: " · ") }
            return JobResult(outputURL: final, outputBytes: fileSize(final) > 0 ? fileSize(final) : bytes, elapsed: elapsed,
                             mediaDuration: mediaDuration, encoderID: stats?.encoderID, usedHardwareEncoder: stats?.usedHardware,
                             averageFPS: stats.map { $0.elapsed > 0 ? Double($0.frames) / $0.elapsed : 0 } ?? 0,
                             passes: passes, targetBytes: target, summary: summary, logURL: nil)
        }

        switch settings.kind {
        case .image:
            let desired = desiredURL(ext: settings.image.format.fileExtension)
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            progress(JobProgress(fraction: 0.1))
            let bytes: Int64
            if let t = settings.targetSize {
                bytes = try ImagePipeline.convertToTarget(source: primary, to: partial, settings: settings, targetBytes: t.bytes)
            } else {
                bytes = try ImagePipeline.convert(source: primary, to: partial, settings: settings)
            }
            log.write("Image → \(settings.image.format.displayName), quality \(settings.image.quality), \(bytes) bytes")
            return try finish(partial: partial, desired: desired, bytes: bytes, mediaDuration: 0, stats: nil, passes: 1,
                              target: settings.targetSize?.bytes, summaryPrefix: "")

        case .pdf:
            let desired = desiredURL(ext: "pdf")
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            let bytes = try ImagePipeline.makePDF(from: req.sources, to: partial, settings: settings, control: control)
            log.write("PDF from \(req.sources.count) images, \(bytes) bytes")
            return try finish(partial: partial, desired: desired, bytes: bytes, mediaDuration: 0, stats: nil, passes: 1,
                              target: nil, summaryPrefix: "\(req.sources.count) pages")

        case .frame:
            let desired = desiredURL(ext: settings.image.format.fileExtension)
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            let asset = AVURLAsset(url: media)
            let t = req.overrides.trimStart ?? settings.image.frameTime
            let bytes = try await ImagePipeline.extractFrame(asset: asset, at: t, to: partial, settings: settings)
            return try finish(partial: partial, desired: desired, bytes: bytes, mediaDuration: 0, stats: nil, passes: 1,
                              target: nil, summaryPrefix: "Frame at \(String(format: "%.2f", t)) s")

        case .contactSheet:
            let info = try await analyzeOrThrow(primary, sidecars: [])
            let sheet = settings.contactSheet
            let desired = desiredURL(ext: sheet.format.fileExtension)
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            progress(JobProgress(fraction: 0.1))
            let bytes = try await ContactSheet.make(source: media, info: info, settings: sheet, to: partial, control: control)
            return try finish(partial: partial, desired: desired, bytes: bytes, mediaDuration: 0, stats: nil, passes: 1,
                              target: nil, summaryPrefix: "\(sheet.columns)×\(sheet.rows) contact sheet")

        case .animation:
            let info = try await analyzeOrThrow(primary, sidecars: [])
            let desired = desiredURL(ext: settings.animation.format.fileExtension)
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            let asset = AVURLAsset(url: media)
            let bytes = try await FrameExporter.animation(asset: asset, to: partial, settings: settings.animation,
                                                          range: trimRange(req.overrides, info.duration), control: control) { f in
                progress(JobProgress(fraction: f))
            }
            return try finish(partial: partial, desired: desired, bytes: bytes, mediaDuration: info.duration, stats: nil, passes: 1,
                              target: nil, summaryPrefix: "")

        case .imageSequence:
            let info = try await analyzeOrThrow(primary, sidecars: [])
            let name = NamingTemplate.render(req.destination.template, .init(name: base, preset: req.preset.name)) + " frames"
            let desired = NamingTemplate.uniqueURL(folder: folder, base: name, ext: "")
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            let fps = settings.video.frameRate.mode == .source ? (info.primaryVideo?.nominalFrameRate ?? 30) : settings.video.frameRate.fps
            let bytes = try await FrameExporter.sequence(asset: AVURLAsset(url: media), to: partial, baseName: base,
                                                         settings: settings, fps: fps, range: trimRange(req.overrides, info.duration),
                                                         control: control) { f in progress(JobProgress(fraction: f)) }
            let count = (try? FileManager.default.contentsOfDirectory(atPath: partial.path).count) ?? 0
            return try finish(partial: partial, desired: desired, bytes: bytes, mediaDuration: info.duration, stats: nil, passes: 1,
                              target: nil, summaryPrefix: "\(count) frames")

        case .video, .audio:
            // Source (single file or merged composition).
            var asset: AVAsset
            var videoComposition: AVVideoComposition?
            var info: MediaInfo
            var settings = settings
            if req.isMerge {
                var infos: [MediaInfo] = []
                var readable: [URL] = []
                for url in req.sources {
                    infos.append(try await control.cancelling { try await analyzeOrThrow(url, sidecars: []) })
                    readable.append(try await ForeignMedia.readableURL(for: url)) // analysed above, so already prepared
                }
                let merged = try await MergeBuilder.build(sources: readable, infos: infos)
                asset = merged.composition
                info = merged.info
                if merged.streamCopyPossible && settings.video.mode == .copy {
                    log.write("Merge: sources match — stream copy")
                } else {
                    videoComposition = merged.videoComposition
                    if settings.video.mode == .copy { settings.video.mode = .encode }
                    log.write("Merge: re-encoding to common settings")
                }
            } else {
                info = try await analyzeOrThrow(primary, sidecars: req.sidecars)
                asset = AVURLAsset(url: media, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            }
            if settings.picture.crop.mode == .auto, !req.isMerge {
                if let c = await CropDetector.detect(url: media, info: info) {
                    settings.picture.crop = c
                    log.write("Auto-crop: top \(c.top) bottom \(c.bottom) left \(c.left) right \(c.right)")
                } else {
                    settings.picture.crop = CropSettings()
                }
            }
            if settings.kind == .video && info.video.isEmpty && !info.audio.isEmpty {
                // Audio-only source through a video preset: produce audio in a sensible container.
                settings.kind = .audio
                settings.container = settings.container == .mov ? .mov : .m4a
            }

            let codecForCorrection = settings.targetSize != nil ? (caps.canEncode(.hevc, allowSoftware: req.allowSoftware) ? VideoCodec.hevc : .h264) : settings.video.codec
            // The overrides carry the trim, cuts, audio shift, chapter titles and metadata.
            var plan = try SettingsResolver.resolve(
                settings: settings, overrides: req.overrides, info: info, capabilities: caps,
                allowSoftware: req.allowSoftware, forceSoftware: req.forceSoftware,
                sizeCorrection: sizeCorrection?.correction(for: codecForCorrection) ?? 1)
            if plan.video == nil && plan.audio.isEmpty {
                throw TranscodeError.invalidSettings("this preset keeps neither video nor audio from this file")
            }
            logPlan(plan, log: log)
            if req.isMerge, plan.edit?.usesComposition == true {
                log.write("Edit: cuts/speed/audio shift aren't applied to merges")
                plan.edit?.keep = [TimeSpan(start: 0, end: info.duration)]
                plan.edit?.speed = 1
                plan.edit?.audioOffset = 0
            }
            if let edit = plan.edit, edit.usesComposition {
                var text = plan.subtitles.passthroughTrackIDs
                if let b = plan.subtitles.burnIn, b.sidecarURL == nil { text.append(b.trackID) }
                asset = try await EditComposition.build(source: asset, plan: edit, videoTrackID: plan.video?.sourceTrackID,
                                                        audioTrackIDs: plan.audio.map(\.sourceTrackID), textTrackIDs: text)
            }

            let outW = plan.video.map { $0.processing?.outputWidth ?? info.primaryVideo?.displayWidth ?? $0.width }
            let outH = plan.video.map { $0.processing?.outputHeight ?? info.primaryVideo?.displayHeight ?? $0.height }
            let desired = desiredURL(ext: plan.container.fileExtension, width: outW, height: outH, codec: plan.video?.codec.shortName)
            let partial = partialURL(desired)
            defer { AtomicOutput.discard(partial: partial) }
            let framesInFlight = caps.framesInFlight

            func encodePass(_ p: TranscodePlan, pass: Int, count: Int) async throws -> PassStats {
                let t = MovieTranscoder(asset: asset, videoComposition: videoComposition, plan: p, outputURL: partial, control: control,
                                        framesInFlight: framesInFlight, pass: pass, passCount: count, progress: progress)
                let stats = try await t.run()
                log.write("Pass \(pass): \(stats.outputBytes) bytes, \(stats.frames) frames in \(String(format: "%.2f", stats.elapsed)) s, encoder \(stats.encoderID ?? "-") hw=\(stats.usedHardware.map { "\($0)" } ?? "-")")
                return stats
            }

            var stats = try await encodePass(plan, pass: 1, count: 1)
            var passes = 1
            if let target = settings.targetSize, var vp = plan.video, vp.mode == .encode {
                let predicted = plan.targetPlan?.predictedBytes ?? target.bytes
                sizeCorrection?.record(codec: vp.codec, predicted: predicted, actual: stats.outputBytes)
                let keep = partial.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).transcode-partial")
                defer { try? FileManager.default.removeItem(at: keep) }
                var bestFit: Int64?
                // Keep the largest output that fits (best quality under the budget).
                func saveIfFits() throws {
                    guard stats.outputBytes <= target.bytes, stats.outputBytes > (bestFit ?? 0) else { return }
                    try? FileManager.default.removeItem(at: keep)
                    try FileManager.default.copyItem(at: partial, to: keep)
                    bestFit = stats.outputBytes
                }
                try saveIfFits()
                // At most two corrective passes.
                while passes < 3 {
                    let actual = stats.outputBytes
                    let over = actual > target.bytes
                    let farUnder = target.useWholeBudget && passes == 1 && plan.targetPlan?.isCapped != true
                        && Double(actual) < Double(target.bytes) * 0.85
                    guard over || farUnder else { break }
                    let newKbps = SizeTargeting.correctedKbps(current: vp.rate.bitrateKbps, target: target.bytes, actual: actual)
                    log.write("Target \(target.bytes) vs actual \(actual): corrective pass at \(newKbps) kb/s")
                    vp.rate.bitrateKbps = newKbps
                    plan.video = vp
                    passes += 1
                    stats = try await encodePass(plan, pass: passes, count: passes)
                    try saveIfFits()
                }
                if let bestFit, stats.outputBytes > target.bytes || bestFit > stats.outputBytes {
                    try? FileManager.default.removeItem(at: partial)
                    try FileManager.default.moveItem(at: keep, to: partial)
                    stats.outputBytes = bestFit
                }
            }
            progress(JobProgress(fraction: 1, pass: passes, passCount: passes, phase: .finalizing))

            // Split into parts (on the AVFoundation intermediate), then rewrap formats AVFoundation can't write.
            let meta = plan.container.needsRewrap ? await rewrapMetadata(plan, intermediate: partial, source: media) : RewrapMetadata()
            func rewrap(_ file: URL) async throws {
                guard plan.container.needsRewrap else { return }
                // AVFoundation and AudioFile go by the extension, so read from a properly named copy.
                let token = UUID().uuidString
                let named = folder.appendingPathComponent(".\(token).transcode-partial.\(plan.container.intermediate.fileExtension)")
                let out = folder.appendingPathComponent(".\(token).transcode-partial")
                try FileManager.default.moveItem(at: file, to: named)
                defer {
                    try? FileManager.default.removeItem(at: named)
                    try? FileManager.default.removeItem(at: out)
                }
                switch plan.container {
                case .flac: try ContainerRewriter.writeFLAC(fromCAF: named, to: out, metadata: meta)
                case .opus: try ContainerRewriter.writeOggOpus(fromCAF: named, to: out, metadata: meta)
                default: try await ContainerRewriter.writeMatroska(fromMovie: named, to: out, metadata: meta, control: control)
                }
                try FileManager.default.moveItem(at: out, to: file)
                log.write("Rewrapped as \(plan.container.displayName)")
            }
            if let rule = splitRule(plan) {
                let parts = try await splitParts(partial, rule: rule, container: plan.container.intermediate, folder: folder, control: control)
                defer { parts.forEach { AtomicOutput.discard(partial: $0) } }
                guard parts.count > 1 else {
                    if let only = parts.first {
                        try? FileManager.default.removeItem(at: partial)
                        try FileManager.default.moveItem(at: only, to: partial)
                    }
                    try await rewrap(partial)
                    return try finish(partial: partial, desired: desired, bytes: fileSize(partial), mediaDuration: plan.outputDuration,
                                      stats: stats, passes: passes, target: settings.targetSize?.bytes, summaryPrefix: plan.summary)
                }
                var finals: [URL] = []
                var base = desired.deletingPathExtension().lastPathComponent
                if replaces {
                    // Parts never replace the original, so they get the usual name, not the temporary one.
                    base = NamingTemplate.render(req.destination.template, .init(name: primary.deletingPathExtension().lastPathComponent, preset: req.preset.name,
                                                                                 width: outW, height: outH, codec: plan.video?.codec.shortName))
                }
                do {
                    for (i, part) in parts.enumerated() {
                        try control.checkpoint()
                        try await rewrap(part)
                        let want = NamingTemplate.uniqueURL(folder: folder, base: "\(base) (Part \(i + 1))", ext: plan.container.fileExtension, avoid: primary)
                        finals.append(try AtomicOutput.commit(partial: part, to: want, source: primary))
                    }
                } catch {
                    // A cancelled or failed split mustn't leave half of its parts looking like a finished one.
                    finals.forEach { try? FileManager.default.removeItem(at: $0) }
                    throw error
                }
                log.write("Split into \(finals.count) parts")
                let total = finals.reduce(Int64(0)) { $0 + fileSize($1) }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                return JobResult(outputURL: finals[0], outputBytes: total, elapsed: elapsed, mediaDuration: plan.outputDuration,
                                 encoderID: stats.encoderID, usedHardwareEncoder: stats.usedHardware,
                                 averageFPS: stats.elapsed > 0 ? Double(stats.frames) / stats.elapsed : 0, passes: passes,
                                 targetBytes: settings.targetSize?.bytes,
                                 summary: "\(finals.count) parts · \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))", logURL: nil)
            }
            try await rewrap(partial)
            return try finish(partial: partial, desired: desired, bytes: fileSize(partial), mediaDuration: plan.outputDuration,
                              stats: stats, passes: passes, target: settings.targetSize?.bytes, summaryPrefix: plan.summary)
        }
    }

    static func splitRule(_ plan: TranscodePlan) -> MediaSplitter.Rule? {
        switch plan.split.mode {
        case .off: return nil
        case .duration: return plan.split.minutes > 0 ? .duration(plan.split.minutes * 60) : nil
        case .size: return plan.split.megabytes > 0 ? .maxBytes(Int64(plan.split.megabytes * 1_000_000)) : nil
        case .chapters:
            let ranges = plan.chapters.map { MediaSplitter.SplitRange(start: $0.start, end: $0.start + $0.duration, title: $0.title) }
            return ranges.count > 1 ? .ranges(ranges) : nil
        }
    }

    /// The splitter infers the container from the file extension, so it works on a properly named copy.
    static func splitParts(_ partial: URL, rule: MediaSplitter.Rule, container: ContainerFormat, folder: URL,
                           control: JobControl) async throws -> [URL] {
        let token = UUID().uuidString
        let named = folder.appendingPathComponent(".\(token).transcode-partial.\(container.fileExtension)")
        try? FileManager.default.removeItem(at: named)
        try FileManager.default.moveItem(at: partial, to: named)
        defer { try? FileManager.default.moveItem(at: named, to: partial) }
        let ext = container.fileExtension
        return try await MediaSplitter.split(named, rule: rule, partURL: { i, _ in
            folder.appendingPathComponent(".\(token)-part\(i + 1).transcode-partial.\(ext)")
        }, control: control)
    }

    /// Tags for rewrapped files: what the intermediate carries, the source's when it doesn't, then the user's edits.
    static func rewrapMetadata(_ plan: TranscodePlan, intermediate: URL, source: URL) async -> RewrapMetadata {
        var m = await RewrapMetadata.load(from: intermediate)
        if plan.preserveMetadata, m.isEmpty { m = await RewrapMetadata.load(from: source) }
        if !plan.preserveMetadata { m = RewrapMetadata() }
        if let t = plan.titleOverride, !t.isEmpty { m.title = t }
        if let e = plan.metadata {
            if let v = e.artist { m.artist = v }
            if let v = e.album { m.album = v }
            if let v = e.year { m.year = v }
            if let v = e.comment { m.comment = v }
            if let v = e.artwork { m.artwork = v }
        }
        return m
    }

    static func partialURL(_ desired: URL) -> URL {
        // Keep the real extension last: AVAssetWriter and ImageIO infer nothing from it, but Finder/QuickLook do.
        AtomicOutput.partialURL(for: desired)
    }

    static func analyzeOrThrow(_ url: URL, sidecars: [URL]) async throws -> MediaInfo {
        let info = try await MediaAnalyzer.analyze(url, sidecars: sidecars)
        if info.kind == .unsupported {
            throw TranscodeError.unsupported(info.unsupportedReason ?? UnsupportedReason(code: .unreadable, detail: "unknown"))
        }
        return info
    }

    static func trimRange(_ o: JobOverrides, _ duration: Double) -> CMTimeRange? {
        guard o.trimStart != nil || o.trimEnd != nil else { return nil }
        let s = CMTime(seconds: o.trimStart ?? 0, preferredTimescale: 600)
        let e = CMTime(seconds: o.trimEnd ?? duration, preferredTimescale: 600)
        return CMTimeRange(start: s, end: e)
    }

    static func logPlan(_ plan: TranscodePlan, log: JobLog) {
        log.write("Plan: \(plan.summary) → \(plan.container.displayName)")
        if let v = plan.video {
            if v.mode == .copy {
                log.write("Video: stream copy (\(v.codec.displayName))")
            } else {
                log.write("Video: \(v.codec.displayName) \(v.width)x\(v.height) encoder=\(v.encoderID) requireHW=\(v.requireHardware) tenBit=\(v.tenBit) fastPath=\(v.isFastPath) rate=\(v.rate.mode.rawValue) q=\(v.rate.quality) kbps=\(v.rate.bitrateKbps) fps=\(v.expectedFPS) toneMap=\(v.toneMap) color=\(v.colorTags.map { "\($0.primaries)/\($0.transfer)" } ?? "source")")
            }
        }
        for a in plan.audio {
            log.write("Audio track \(a.sourceTrackID): \(a.mode.rawValue) \(a.codec.displayName) \(a.bitrateKbps)k \(a.channels)ch \(a.sampleRate) Hz gain \(a.gainDB) dB norm \(a.normalization.rawValue)")
        }
        if !plan.chapters.isEmpty { log.write("Chapters: \(plan.chapters.count)") }
        if !plan.subtitles.passthroughTrackIDs.isEmpty || !plan.subtitles.sidecars.isEmpty || plan.subtitles.burnIn != nil {
            log.write("Subtitles: copy \(plan.subtitles.passthroughTrackIDs.count), sidecar \(plan.subtitles.sidecars.count), burn-in \(plan.subtitles.burnIn?.displayName ?? "none")")
        }
        if let e = plan.edit {
            log.write("Edit: keep \(e.keep.map { String(format: "%.2f–%.2f", $0.start, $0.end) }.joined(separator: ", ")) · speed \(e.speed)× · audio \(String(format: "%+.3f", e.audioOffset)) s · fade \(e.fadeIn)/\(e.fadeOut) s · composition=\(e.usesComposition)")
        }
        if let s = plan.trimStart { log.write("Trim start \(s)") }
        if let e = plan.trimEnd { log.write("Trim end \(e)") }
    }

    static func formatMB(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000
        return mb.rounded() == mb ? "\(Int(mb)) MB" : String(format: "%.1f MB", mb)
    }
}
