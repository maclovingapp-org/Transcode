import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

public struct VideoPlan: Sendable {
    public var mode: StreamMode
    public var sourceTrackID: Int32
    public var codec: VideoCodec
    public var encoderID: String
    public var requireHardware: Bool
    public var readerPixelFormat: OSType
    public var encoderPixelFormat: OSType
    public var tenBit: Bool
    public var chroma422: Bool
    public var width: Int
    public var height: Int
    /// nil = fast path (decoded buffers go straight to the encoder).
    public var processing: ProcessingPlan?
    public var writeTransform: CGAffineTransform
    public var rate: RateControl
    public var profile: VideoProfile
    public var entropy: EntropyMode
    public var keyframeInterval: Double
    public var allowFrameReordering: Bool
    public var allIntra: Bool
    public var prioritizeSpeed: Bool
    public var frameRate: FrameRateRule
    public var expectedFPS: Double
    public var colorTags: ColorTags?
    public var toneMap: Bool
    public var preserveDynamicHDR: Bool
    public var keyframesAtChapters: Bool
    /// AI stages (filled in by the resolver when enabled and supported).
    public var upscale: Int = 1
    public var interpolateToFPS: Double? = nil
    public var temporalDenoise: Double = 0
    /// Size of decoded frames (storage orientation), for the AI stages.
    public var sourceWidth = 0
    public var sourceHeight = 0

    public var isFastPath: Bool { mode == .encode && processing == nil && upscale == 1 && interpolateToFPS == nil && temporalDenoise == 0 }
}

public struct AudioTrackPlan: Sendable, Hashable {
    public var sourceTrackID: Int32
    public var mode: StreamMode
    public var codec: AudioCodec
    public var bitrateKbps: Int
    public var channels: Int
    public var sampleRate: Int
    public var gainDB: Double
    public var normalization: Normalization
    public var languageCode: String?
    public var isDefault: Bool
    public var isolateVoice: Bool = false
}

public struct SubtitlePlan: Sendable, Hashable {
    /// Embedded text tracks to copy as-is.
    public var passthroughTrackIDs: [Int32] = []
    /// Sidecar files to embed as tx3g soft subtitles.
    public var sidecars: [SubtitleTrackInfo] = []
    /// Track to burn into the picture.
    public var burnIn: SubtitleTrackInfo?
    public var style = SubtitleStyle()
}

public struct TranscodePlan: Sendable {
    public var kind: OutputKind
    public var container: ContainerFormat
    public var video: VideoPlan?
    public var audio: [AudioTrackPlan]
    public var subtitles: SubtitlePlan
    public var chapters: [ChapterInfo]
    public var preserveMetadata: Bool
    public var titleOverride: String?
    /// Seconds; nil = whole file.
    public var trimStart: Double?
    public var trimEnd: Double?
    public var preciseTrim: Bool
    public var fastStart: Bool
    public var duration: Double
    public var targetPlan: SizeTargeting.Plan?
    /// One-line description of the plan for the UI.
    public var summary: String
    /// Cuts, speed, audio shift and fades. When it `usesComposition`, the job reads an edited composition and
    /// `trimStart`/`trimEnd` are nil (the trim is part of the edit).
    public var edit: EditPlan? = nil
    public var metadata: MetadataEdits? = nil
    public var split = SplitSettings()

    public var outputDuration: Double {
        if let edit, edit.usesComposition { return edit.outputDuration }
        let s = trimStart ?? 0
        let e = trimEnd ?? duration
        return max(0, min(e, duration) - s)
    }
}

public enum SettingsResolver {
    /// Turns preset settings + overrides + source analysis into a concrete plan this Mac can run.
    public static func resolve(
        settings raw: EncodeSettings,
        overrides: JobOverrides = JobOverrides(),
        info: MediaInfo,
        capabilities caps: Capabilities,
        allowSoftware: Bool = false,
        forceSoftware: Bool = false,
        sizeCorrection: Double = 1
    ) throws -> TranscodePlan {
        var s = raw.applying(overrides)
        let allowSW = allowSoftware || s.allowSoftwareEncoder
        var plan = TranscodePlan(
            kind: s.kind, container: s.container, video: nil, audio: [], subtitles: SubtitlePlan(),
            chapters: [], preserveMetadata: s.options.preserveMetadata, titleOverride: overrides.metadataTitle,
            trimStart: overrides.trimStart, trimEnd: overrides.trimEnd, preciseTrim: overrides.preciseTrim,
            fastStart: s.options.fastStart && s.container.isMPEG4Family, duration: info.duration,
            targetPlan: nil, summary: "")
        if let t = plan.trimStart, t <= 0.001 { plan.trimStart = nil }
        if let e = plan.trimEnd, e >= info.duration - 0.001 { plan.trimEnd = nil }
        plan.metadata = overrides.metadata
        plan.split = s.split

        // Timeline edits. Anything beyond a plain trim rebuilds the timeline, so streams must be re-encoded.
        if s.kind == .video || s.kind == .audio,
           let edit = EditPlan.resolve(settings: s.edit, trimStart: plan.trimStart, trimEnd: plan.trimEnd,
                                       removed: overrides.removedRanges, audioOffset: overrides.audioOffset, duration: info.duration) {
            plan.edit = edit
            if edit.usesComposition {
                plan.trimStart = nil
                plan.trimEnd = nil
            }
            if edit.usesComposition || edit.hasFades {
                if s.video.mode == .copy { s.video.mode = .encode }
                if s.audio.mode == .copy { s.audio.mode = .encode }
                s.audio.passthroughWhenCompatible = false
            }
            if edit.dropAudio { s.audio.mode = .remove }
        }

        // Audio-only outputs from video sources drop the picture.
        if s.kind == .audio { s.video.mode = .remove }
        if !s.container.isVideoContainer { s.video.mode = .remove }

        // Target size overrides rate control / geometry.
        if let target = s.targetSize {
            if s.kind == .audio || info.video.isEmpty || s.video.mode == .remove {
                let (kbps, codec) = try SizeTargeting.audioKbps(targetBytes: target.bytes, duration: plan.outputDuration)
                s.audio.mode = .encode
                s.audio.codec = codec
                s.audio.bitrateKbps = kbps
                s.audio.tracks = .first
                if s.container.isAudioContainer && !caps.canWriteAudio(codec, in: s.container) { s.container = .m4a }
                plan.container = s.container
            } else if let v = info.primaryVideo {
                let a = info.audio.first
                let hevcOK = caps.canEncode(.hevc, allowSoftware: allowSW)
                var input = SizeTargeting.Input(
                    targetBytes: target.bytes, duration: plan.outputDuration,
                    sourceWidth: croppedDisplaySize(v, s.picture).width, sourceHeight: croppedDisplaySize(v, s.picture).height,
                    sourceFPS: v.nominalFrameRate, hasAudio: a != nil && s.audio.mode != .remove,
                    sourceAudioIsAAC: a?.formatFourCC == "aac", sourceAudioKbps: a?.estimatedBitrate ?? 0,
                    hevcAvailable: hevcOK, preferH264: s.video.codec == .h264 && s.video.mode == .encode,
                    correction: sizeCorrection)
                input.sourceVideoKbps = v.estimatedBitrate / 1000
                let tp = try SizeTargeting.plan(input)
                s.video.mode = .encode
                s.video.codec = tp.codec
                s.video.rate = .average(tp.videoKbps, peak: 1.5)
                s.video.resolution = .fit(max(tp.width, tp.height), max(tp.width, tp.height))
                s.video.resolution.width = tp.width
                s.video.resolution.height = tp.height
                if tp.fps < v.nominalFrameRate - 0.5 { s.video.frameRate = .peak(tp.fps) }
                s.video.bitDepth = .auto
                s.audio.tracks = .first
                if tp.audioPassthrough {
                    s.audio.mode = .copy
                } else if s.audio.mode != .remove {
                    s.audio.mode = .encode
                    s.audio.codec = tp.audioCodec
                    s.audio.bitrateKbps = tp.audioKbps
                    s.audio.mixdown = .stereo
                }
                if !s.container.isVideoContainer { s.container = .mp4 }
                plan.container = s.container
                plan.targetPlan = tp
            }
        }

        if let v = info.primaryVideo, s.video.mode != .remove, s.container.isVideoContainer {
            plan.video = try resolveVideo(s, v, info: info, caps: caps, allowSoftware: allowSW, forceSoftware: forceSoftware,
                                          edit: plan.edit, outputDuration: plan.outputDuration)
        }

        plan.audio = resolveAudio(s, info: info, caps: caps, container: plan.container)
        plan.subtitles = resolveSubtitles(s, info: info, container: plan.container, hasVideo: plan.video != nil)
        if plan.subtitles.burnIn != nil, var vp = plan.video {
            if vp.mode == .copy {
                throw TranscodeError.invalidSettings("burned-in subtitles need the video to be re-encoded")
            }
            var proc = vp.processing ?? fastPathAsProcessing(vp, source: v(info))
            proc.burnInSubtitles = true
            vp.processing = proc
            vp.writeTransform = .identity
            plan.video = vp
        }

        if s.options.preserveChapters && (plan.container.isVideoContainer || plan.container == .m4a || plan.container == .m4b) {
            var chapters = info.chapters
            if let titles = overrides.chapterTitles {
                for (i, t) in titles.enumerated() where i < chapters.count && !t.isEmpty { chapters[i].title = t }
            }
            plan.chapters = plan.edit?.usesComposition == true ? plan.edit!.map(chapters: chapters) : chapters
        }
        plan.summary = summarize(plan, info: info)
        return plan
    }

    private static func v(_ info: MediaInfo) -> VideoTrackInfo { info.primaryVideo! }

    static func croppedDisplaySize(_ v: VideoTrackInfo, _ picture: PictureSettings) -> (width: Int, height: Int) {
        var w = v.displayWidth, h = v.displayHeight
        if picture.rotation % 180 != 0 { swap(&w, &h) }
        if picture.crop.mode == .manual {
            w -= picture.crop.left + picture.crop.right
            h -= picture.crop.top + picture.crop.bottom
        }
        return (max(2, w), max(2, h))
    }

    static func resolveVideo(_ s: EncodeSettings, _ v: VideoTrackInfo, info: MediaInfo, caps: Capabilities,
                             allowSoftware: Bool, forceSoftware: Bool, edit: EditPlan? = nil, outputDuration: Double = 0) throws -> VideoPlan {
        let vs = s.video
        let sourceTags: ColorTags? = {
            guard let p = v.colorPrimaries, let t = v.transferFunction, let m = v.yCbCrMatrix else { return nil }
            return ColorTags(primaries: p, transfer: t, matrix: m)
        }()

        if vs.mode == .copy {
            return VideoPlan(
                mode: .copy, sourceTrackID: v.trackID, codec: v.codec ?? .h264, encoderID: "passthrough",
                requireHardware: false, readerPixelFormat: 0, encoderPixelFormat: 0, tenBit: v.bitDepth > 8,
                chroma422: false, width: v.encodedWidth, height: v.encodedHeight, processing: nil,
                writeTransform: v.affineTransform, rate: vs.rate, profile: .auto, entropy: .auto, keyframeInterval: 0,
                allowFrameReordering: true, allIntra: false, prioritizeSpeed: false, frameRate: .source,
                expectedFPS: v.nominalFrameRate, colorTags: sourceTags, toneMap: false, preserveDynamicHDR: true,
                keyframesAtChapters: false)
        }

        // Codec & encoder.
        var codec = vs.codec
        if s.sourceBitrateFactor > 0, let src = v.codec, src == .hevc || src == .h264 { codec = src }
        guard let enc = caps.encoder(codec) else { throw TranscodeError.hardwareEncoderUnavailable(codec: codec.displayName) }
        let forceSW = forceSoftware && enc.softwareEncoderID != nil
        let useHW = enc.hardwareEncoderID != nil && !forceSW
        guard let encoderID = useHW ? enc.hardwareEncoderID : ((allowSoftware || forceSW) ? enc.softwareEncoderID : nil) else {
            throw TranscodeError.hardwareEncoderUnavailable(codec: codec.displayName)
        }

        // Bit depth / HDR.
        let sourceTen = v.bitDepth > 8 || v.hdr.isHDR
        var tenBit: Bool
        switch vs.bitDepth {
        case .eight: tenBit = false
        case .ten: tenBit = codec.supportsTenBit
        case .auto: tenBit = codec.supportsTenBit && sourceTen
        }
        if codec == .hevc && tenBit && !(enc.supportsTenBit || !useHW) { tenBit = false }
        if codec.isProRes { tenBit = true }
        let chroma422 = codec == .hevc && vs.chroma == .yuv422 && enc.supports422
        let toneMap = v.hdr.isHDR && (vs.hdr == .toneMapSDR || !tenBit || codec == .h264 || codec == .jpeg)

        var tags: ColorTags? = sourceTags
        if toneMap { tags = .bt709 }
        switch vs.colorSpace {
        case .source: break
        case .bt709: tags = .bt709
        case .bt2020: tags = toneMap || !tenBit ? .bt2020SDR : (sourceTags?.isHDR == true ? sourceTags : .bt2020SDR)
        case .displayP3: tags = .displayP3
        }
        let colorConversion = vs.colorSpace != .source && tags != sourceTags

        // AI stages. Upscaling happens before the Core Image pass, so geometry works on the upscaled picture.
        let speedForAI = edit?.usesComposition == true ? edit!.speed : 1
        let srcFPSForAI = v.nominalFrameRate > 0 ? v.nominalFrameRate : 30
        var upscale = 1
        if s.enhance.upscale > 1, caps.superResolutionScales.contains(s.enhance.upscale),
           SuperResolutionUpscaler.isSupported(width: v.encodedWidth, height: v.encodedHeight, scale: s.enhance.upscale) {
            upscale = s.enhance.upscale
        }
        var interpolate: Double?
        if caps.frameInterpolation {
            let played = srcFPSForAI * speedForAI
            if s.enhance.frameRateBoost > played + 1 {
                interpolate = s.enhance.frameRateBoost
            } else if edit?.interpolateSlowMotion == true, played < srcFPSForAI - 1 {
                interpolate = srcFPSForAI
            }
        }
        let temporalDenoise = s.filters.denoise != .off && caps.temporalNoiseFilter ? s.filters.denoise.amount : 0
        let aiStages = upscale > 1 || interpolate != nil || temporalDenoise > 0

        // Geometry.
        var (dispW, dispH) = croppedDisplaySize(v, s.picture)
        dispW *= upscale
        dispH *= upscale
        let (outW, outH, picW, picH) = outputGeometry(rule: vs.resolution, srcW: dispW, srcH: dispH)

        let deinterlace = s.filters.deinterlace == .on || (s.filters.deinterlace == .auto && v.isInterlaced)
        // Matroska has no rotation flag: bake the orientation into the picture.
        let userGeometry = !s.picture.isIdentity || s.picture.crop.mode == .auto || (s.container == .mkv && !v.affineTransform.isIdentity)
        let resized = outW != v.displayWidth || outH != v.displayHeight
        let fades = edit?.hasFades == true
        let needsProcessing = userGeometry || resized || deinterlace || s.filters.denoise != .off
            || s.filters.sharpen != .off || s.filters.grayscale || toneMap || colorConversion
            || abs(v.pixelAspectRatio - 1) > 0.01 || fades || s.watermark.isActive || aiStages

        var processing: ProcessingPlan?
        if needsProcessing {
            var p = ProcessingPlan()
            p.orientations = [ProcessingPlan.orientation(rotation: v.rotation, mirrored: v.isMirrored),
                              ProcessingPlan.orientation(rotation: s.picture.rotation, mirrored: false)]
            if s.picture.flipHorizontal { p.orientations.append(.upMirrored) }
            if s.picture.flipVertical { p.orientations.append(.downMirrored) }
            if s.picture.crop.mode == .manual, !s.picture.crop.isIdentity {
                var w = v.displayWidth, h = v.displayHeight
                if s.picture.rotation % 180 != 0 { swap(&w, &h) }
                let c = s.picture.crop
                let u = CGFloat(upscale)
                p.crop = CGRect(x: CGFloat(c.left) * u, y: CGFloat(c.top) * u,
                                width: CGFloat(max(2, w - c.left - c.right)) * u, height: CGFloat(max(2, h - c.top - c.bottom)) * u)
            }
            p.deinterlace = deinterlace
            p.denoise = temporalDenoise > 0 ? 0 : s.filters.denoise.amount
            p.sharpen = s.filters.sharpen.amount
            p.grayscale = s.filters.grayscale
            p.toneMapToSDR = toneMap
            p.sourceHeadroom = v.hdr == .hlg ? 4.9 : 10
            p.pictureWidth = picW
            p.pictureHeight = picH
            p.outputWidth = outW
            p.outputHeight = outH
            p.fill = vs.resolution.fill
            p.scaler = s.picture.scaler
            if s.watermark.isActive { p.watermark = s.watermark }
            if fades, let edit {
                p.fadeIn = edit.fadeIn
                p.fadeOut = edit.fadeOut
                p.fadeTotal = outputDuration
            }
            processing = p
        }

        let alpha = v.hasAlpha && (codec == .prores4444 || codec == .prores4444XQ)
        let encoderFormat = PixelFormats.encoderInput(codec: codec, tenBit: tenBit, chroma422: chroma422, alpha: alpha)
        let readerFormat: OSType = processing == nil
            ? encoderFormat
            : (sourceTen ? PixelFormats.yuv420_10 : PixelFormats.yuv420_8)

        // Encoded size: fast path keeps the storage size and writes the source transform.
        let (encW, encH) = processing == nil ? (v.encodedWidth, v.encodedHeight) : (outW, outH)

        // Rate control.
        var rate = vs.rate
        if s.sourceBitrateFactor > 0, v.estimatedBitrate > 0 {
            rate = .average(max(300, Int(v.estimatedBitrate * s.sourceBitrateFactor / 1000)), peak: 2)
        }

        // Frame rate. Speeding up packs more source frames into each output second: keep the source rate.
        let speed = edit?.usesComposition == true ? edit!.speed : 1
        let srcFPS = v.nominalFrameRate > 0 ? v.nominalFrameRate : 30
        let playedFPS = srcFPS * speed
        var fr = vs.frameRate
        if speed > 1.001, fr.mode == .source { fr = .peak(min(srcFPS, 60)) }
        if fr.mode == .peak && fr.fps >= playedFPS - 0.01 { fr = .source }
        let played = interpolate ?? playedFPS
        let expected: Double = switch fr.mode {
        case .source: played
        case .peak: min(played, fr.fps)
        case .constant: fr.fps
        }

        return VideoPlan(
            mode: .encode, sourceTrackID: v.trackID, codec: codec, encoderID: encoderID, requireHardware: useHW,
            readerPixelFormat: readerFormat, encoderPixelFormat: encoderFormat, tenBit: tenBit, chroma422: chroma422,
            width: encW, height: encH, processing: processing,
            writeTransform: processing == nil ? v.affineTransform : .identity,
            rate: rate, profile: vs.profile, entropy: vs.entropy, keyframeInterval: vs.keyframeInterval,
            allowFrameReordering: vs.allowFrameReordering, allIntra: vs.allIntra, prioritizeSpeed: vs.prioritizeSpeed,
            frameRate: fr, expectedFPS: expected, colorTags: tags, toneMap: toneMap,
            preserveDynamicHDR: !toneMap && v.hdr != .sdr, keyframesAtChapters: vs.keyframesAtChapters,
            upscale: upscale, interpolateToFPS: interpolate, temporalDenoise: temporalDenoise,
            sourceWidth: v.encodedWidth, sourceHeight: v.encodedHeight)
    }

    static func fastPathAsProcessing(_ vp: VideoPlan, source v: VideoTrackInfo) -> ProcessingPlan {
        var p = ProcessingPlan()
        p.orientations = [ProcessingPlan.orientation(rotation: v.rotation, mirrored: v.isMirrored)]
        p.pictureWidth = v.displayWidth
        p.pictureHeight = v.displayHeight
        p.outputWidth = v.displayWidth
        p.outputHeight = v.displayHeight
        return p
    }

    /// Returns (frameW, frameH, pictureW, pictureH), all even.
    public static func outputGeometry(rule: ResolutionRule, srcW: Int, srcH: Int) -> (Int, Int, Int, Int) {
        func even(_ x: Double) -> Int { max(2, Int((x / 2).rounded()) * 2) }
        let w = Double(srcW), h = Double(srcH)
        switch rule.mode {
        case .source:
            return (even(w), even(h), even(w), even(h))
        case .scale:
            let f = max(0.05, rule.factor)
            return (even(w * f), even(h * f), even(w * f), even(h * f))
        case .fit:
            var bw = Double(rule.width), bh = Double(rule.height)
            // Match the box to the source orientation so "1080p" means 1080p for portrait clips too.
            if (h > w) != (bh > bw) { swap(&bw, &bh) }
            var s = min(bw / w, bh / h)
            if !rule.allowUpscale { s = min(1, s) }
            return (even(w * s), even(h * s), even(w * s), even(h * s))
        case .exact:
            let fw = Double(rule.width), fh = Double(rule.height)
            switch rule.fill {
            case .stretch:
                return (even(fw), even(fh), even(fw), even(fh))
            case .letterbox:
                let s = min(fw / w, fh / h)
                return (even(fw), even(fh), even(w * s), even(h * s))
            case .crop:
                // Scale to cover; the processor crops the centre to the frame.
                let s = max(fw / w, fh / h)
                return (even(fw), even(fh), even(w * s), even(h * s))
            }
        }
    }

    static func resolveAudio(_ s: EncodeSettings, info: MediaInfo, caps: Capabilities, container: ContainerFormat) -> [AudioTrackPlan] {
        guard s.audio.mode != .remove, !info.audio.isEmpty, container != .pdf, !container.isImage else { return [] }
        let a = s.audio
        var indices: [Int]
        switch a.tracks {
        case .first: indices = [info.audio.firstIndex { $0.isEnabled } ?? 0]
        case .all: indices = Array(info.audio.indices)
        case .selected: indices = a.selectedTracks.filter { info.audio.indices.contains($0) }
        }
        if indices.isEmpty { indices = [0] }
        // Single-track containers.
        if [.wav, .aiff, .caf, .flac, .opus].contains(container) { indices = [indices[0]] }

        var codec = a.codec
        if !caps.canWriteAudio(codec, in: container) {
            codec = switch container {
            case .flac: .flac
            case .opus: .opus
            case .wav, .aiff: .pcm16
            default: .aac
            }
        }

        return indices.enumerated().map { order, idx in
            let src = info.audio[idx]
            var mode = a.mode
            if mode == .encode, a.passthroughWhenCompatible, isPassthroughCompatible(src, codec: codec, container: container, mixdown: a.mixdown) {
                mode = .copy
            }
            if mode == .copy && !canCopy(src, into: container) { mode = .encode }
            var channels = a.mixdown.channelCount ?? src.channels
            if codec == .heAACv2 { channels = 2 }
            if channels > 2 && channels != 6 && !codec.isPCM { channels = 2 }
            if codec == .aac || codec == .heAAC || codec == .heAACv2 { channels = min(channels, 6) }
            var rate = a.sampleRate ?? Int(src.sampleRate.rounded())
            switch codec {
            case .aac: rate = min(48_000, max(8_000, rate))
            case .heAAC, .heAACv2: rate = rate >= 44_100 ? min(48_000, rate) : 44_100
            case .opus: rate = 48_000
            default: rate = max(8_000, min(192_000, rate))
            }
            return AudioTrackPlan(
                sourceTrackID: src.trackID, mode: mode, codec: codec, bitrateKbps: a.bitrateKbps, channels: max(1, channels),
                sampleRate: rate, gainDB: a.gainDB, normalization: a.normalization, languageCode: src.languageCode,
                isDefault: order == 0, isolateVoice: a.isolateVoice)
        }
    }

    static func isPassthroughCompatible(_ src: AudioTrackInfo, codec: AudioCodec, container: ContainerFormat, mixdown: Mixdown) -> Bool {
        let sameCodec: Bool = switch codec {
        case .aac: src.formatFourCC == "aac"
        case .alac: src.formatFourCC == "alac"
        default: false
        }
        let passthroughOnly = src.formatFourCC == "ac-3" || src.formatFourCC == "ec-3"
        return (sameCodec && (mixdown == .source || mixdown.channelCount == src.channels)) || passthroughOnly
    }

    static func canCopy(_ src: AudioTrackInfo, into container: ContainerFormat) -> Bool {
        switch container {
        case .mp4, .m4v, .mov: return ["aac", "alac", "ac-3", "ec-3", ".mp3", "lpcm", "opus", "flac"].contains(src.formatFourCC) || container == .mov
        case .m4a: return ["aac", "alac"].contains(src.formatFourCC)
        case .caf: return true
        default: return false
        }
    }

    static func resolveSubtitles(_ s: EncodeSettings, info: MediaInfo, container: ContainerFormat, hasVideo: Bool) -> SubtitlePlan {
        var plan = SubtitlePlan(style: s.subtitles.style)
        guard hasVideo, container.isVideoContainer else { return plan }
        switch s.subtitles.mode {
        case .none:
            break
        case .soft:
            plan.passthroughTrackIDs = info.subtitles.filter { $0.sidecarURL == nil && ["tx3g", "text", "wvtt"].contains($0.formatFourCC) }.map(\.trackID)
            plan.sidecars = info.subtitles.filter { $0.sidecarURL != nil }
        case .burnIn:
            if info.subtitles.indices.contains(s.subtitles.burnInTrack) {
                plan.burnIn = info.subtitles[s.subtitles.burnInTrack]
            } else {
                plan.burnIn = info.subtitles.first
            }
        }
        return plan
    }

    static func summarize(_ plan: TranscodePlan, info: MediaInfo) -> String {
        if let tp = plan.targetPlan { return tp.summary }
        var parts: [String] = []
        if let v = plan.video {
            if v.mode == .copy {
                parts.append("\(v.codec.shortName) copied")
            } else {
                let short = min(v.processing?.outputWidth ?? info.primaryVideo?.displayWidth ?? v.width,
                                v.processing?.outputHeight ?? info.primaryVideo?.displayHeight ?? v.height)
                parts.append("\(short)p")
                parts.append(v.expectedFPS.rounded() == v.expectedFPS ? "\(Int(v.expectedFPS)) fps" : String(format: "%.2f fps", v.expectedFPS))
                var codec = v.codec.shortName
                if v.tenBit && !v.codec.isProRes { codec += " 10-bit" }
                if v.colorTags?.isHDR == true { codec += " HDR" }
                parts.append(codec)
                switch v.rate.mode {
                case .quality where v.codec.supportsBitrateControl: parts.append("Quality \(Int((v.rate.quality * 100).rounded()))%")
                case .averageBitrate, .constantBitrate:
                    let mbps = Double(v.rate.bitrateKbps) / 1000
                    parts.append(mbps >= 1 ? String(format: "~%.1f Mb/s", mbps) : "~\(v.rate.bitrateKbps) kb/s")
                default: break
                }
            }
        }
        if let a = plan.audio.first {
            if a.mode == .copy {
                parts.append("audio copied")
            } else if a.codec.usesBitrate {
                parts.append("\(a.codec.displayName) \(a.bitrateKbps)k")
            } else {
                parts.append(a.codec.displayName)
            }
        }
        return parts.joined(separator: " · ")
    }
}
