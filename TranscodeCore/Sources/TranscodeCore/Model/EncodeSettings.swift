import Foundation

/// What kind of output a job produces.
public enum OutputKind: String, Codable, Sendable, CaseIterable, Hashable {
    /// Video file (re-encode, stream copy or a mix of both).
    case video
    /// Audio-only file.
    case audio
    /// Still image → still image.
    case image
    /// Video → animated GIF / APNG / HEICS.
    case animation
    /// Video → numbered still frames.
    case imageSequence
    /// Images → a single PDF.
    case pdf
    /// A single frame from a video.
    case frame
    /// A grid of thumbnails from a video, as one image.
    case contactSheet
}

/// How a stream is handled.
public enum StreamMode: String, Codable, Sendable, CaseIterable, Hashable {
    case encode, copy, remove
}

public struct RateControl: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable { case quality, averageBitrate, constantBitrate }
    public var mode: Mode = .quality
    /// 0…1, used by `.quality`.
    public var quality: Double = 0.65
    /// Kilobits per second, used by bitrate modes.
    public var bitrateKbps: Int = 8_000
    /// Peak cap as a multiple of the average (DataRateLimits) for ABR. 0 disables the cap.
    public var peakMultiplier: Double = 1.5

    public init(mode: Mode = .quality, quality: Double = 0.65, bitrateKbps: Int = 8_000, peakMultiplier: Double = 1.5) {
        self.mode = mode
        self.quality = quality
        self.bitrateKbps = bitrateKbps
        self.peakMultiplier = peakMultiplier
    }

    public static func quality(_ q: Double) -> RateControl { RateControl(mode: .quality, quality: q) }
    public static func average(_ kbps: Int, peak: Double = 1.5) -> RateControl {
        RateControl(mode: .averageBitrate, bitrateKbps: kbps, peakMultiplier: peak)
    }
}

public struct ResolutionRule: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Keep the source size.
        case source
        /// Scale down (never up) to fit inside width×height.
        case fit
        /// Produce exactly width×height; `fill` controls letterboxing vs cropping.
        case exact
        /// Scale by a factor.
        case scale
    }
    public enum Fill: String, Codable, Sendable, CaseIterable {
        /// Letterbox / pillarbox to preserve the whole picture.
        case letterbox
        /// Crop to fill the frame.
        case crop
        /// Stretch (ignores aspect ratio).
        case stretch
    }
    public var mode: Mode = .source
    public var width: Int = 1920
    public var height: Int = 1080
    public var factor: Double = 1
    public var fill: Fill = .letterbox
    public var allowUpscale: Bool = false

    public init(mode: Mode = .source, width: Int = 1920, height: Int = 1080, factor: Double = 1, fill: Fill = .letterbox, allowUpscale: Bool = false) {
        self.mode = mode
        self.width = width
        self.height = height
        self.factor = factor
        self.fill = fill
        self.allowUpscale = allowUpscale
    }

    public static let source = ResolutionRule()
    public static func fit(_ w: Int, _ h: Int) -> ResolutionRule { ResolutionRule(mode: .fit, width: w, height: h) }
    public static func exact(_ w: Int, _ h: Int, fill: Fill = .crop) -> ResolutionRule {
        ResolutionRule(mode: .exact, width: w, height: h, fill: fill, allowUpscale: true)
    }
}

public struct FrameRateRule: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Keep source timestamps (VFR preserved).
        case source
        /// Keep source timing but drop frames above a peak.
        case peak
        /// Constant frame rate (duplicate/drop to a fixed grid).
        case constant
    }
    public var mode: Mode = .source
    public var fps: Double = 30

    public init(mode: Mode = .source, fps: Double = 30) {
        self.mode = mode
        self.fps = fps
    }

    public static let source = FrameRateRule()
    public static func peak(_ fps: Double) -> FrameRateRule { FrameRateRule(mode: .peak, fps: fps) }
    public static func constant(_ fps: Double) -> FrameRateRule { FrameRateRule(mode: .constant, fps: fps) }
}

public enum VideoProfile: String, Codable, Sendable, CaseIterable, Hashable {
    case auto
    case h264Baseline, h264Main, h264High
    case hevcMain, hevcMain10, hevcMain42210

    public var displayName: String {
        switch self {
        case .auto: "Automatic"
        case .h264Baseline: "Baseline"
        case .h264Main: "Main"
        case .h264High: "High"
        case .hevcMain: "Main"
        case .hevcMain10: "Main 10"
        case .hevcMain42210: "Main 4:2:2 10"
        }
    }
}

public enum BitDepth: String, Codable, Sendable, CaseIterable, Hashable {
    /// 10-bit if the source is 10-bit/HDR and the codec supports it, else 8-bit.
    case auto
    case eight
    case ten
}

public enum ChromaSubsampling: String, Codable, Sendable, CaseIterable, Hashable {
    case yuv420, yuv422
}

public enum HDRHandling: String, Codable, Sendable, CaseIterable, Hashable {
    /// Keep HDR (HDR10 / HLG / Dolby Vision 8.4 metadata) when the output can carry it.
    case preserve
    /// Tone-map to SDR BT.709.
    case toneMapSDR
}

public enum OutputColorSpace: String, Codable, Sendable, CaseIterable, Hashable {
    case source, bt709, bt2020, displayP3
}

public enum EntropyMode: String, Codable, Sendable, CaseIterable, Hashable {
    case auto, cabac, cavlc
}

public struct VideoSettings: Codable, Sendable, Hashable {
    public var mode: StreamMode = .encode
    public var codec: VideoCodec = .hevc
    public var rate: RateControl = .quality(0.65)
    public var profile: VideoProfile = .auto
    public var bitDepth: BitDepth = .auto
    public var chroma: ChromaSubsampling = .yuv420
    public var entropy: EntropyMode = .auto
    /// Seconds between keyframes. 0 = encoder default.
    public var keyframeInterval: Double = 2
    public var allowFrameReordering: Bool = true
    public var allIntra: Bool = false
    public var resolution: ResolutionRule = .source
    public var frameRate: FrameRateRule = .source
    public var hdr: HDRHandling = .preserve
    public var colorSpace: OutputColorSpace = .source
    public var prioritizeSpeed: Bool = false
    /// Force a keyframe at every chapter start.
    public var keyframesAtChapters: Bool = true

    public init() {}

    public init(codec: VideoCodec, rate: RateControl = .quality(0.65)) {
        self.codec = codec
        self.rate = rate
    }
}

public enum Mixdown: String, Codable, Sendable, CaseIterable, Hashable {
    case source, mono, stereo, surround51

    public var channelCount: Int? {
        switch self {
        case .source: nil
        case .mono: 1
        case .stereo: 2
        case .surround51: 6
        }
    }

    public var displayName: String {
        switch self {
        case .source: "Same as source"
        case .mono: "Mono"
        case .stereo: "Stereo"
        case .surround51: "5.1 Surround"
        }
    }
}

public enum Normalization: String, Codable, Sendable, CaseIterable, Hashable {
    case none
    /// Scale so the loudest peak sits at −1 dBFS.
    case peak
    /// Gated RMS loudness normalisation to about −16 LUFS (approximation of EBU R128).
    case loudness
}

public enum AudioTrackSelection: String, Codable, Sendable, CaseIterable, Hashable {
    case first, all, selected
}

public struct AudioSettings: Codable, Sendable, Hashable {
    public var mode: StreamMode = .encode
    public var codec: AudioCodec = .aac
    /// Kilobits per second per track (for lossy codecs).
    public var bitrateKbps: Int = 192
    public var mixdown: Mixdown = .source
    /// nil = keep source sample rate.
    public var sampleRate: Int? = nil
    public var gainDB: Double = 0
    public var normalization: Normalization = .none
    public var tracks: AudioTrackSelection = .all
    /// Source audio track indices (0-based among audio tracks) when `tracks == .selected`.
    public var selectedTracks: [Int] = []
    /// Copy the source track when it's already in a compatible codec.
    public var passthroughWhenCompatible: Bool = false
    /// Apple's Sound Isolation: keep speech, remove background noise.
    public var isolateVoice: Bool = false

    public init() {}

    enum CodingKeys: String, CodingKey {
        case mode, codec, bitrateKbps, mixdown, sampleRate, gainDB, normalization, tracks, selectedTracks, passthroughWhenCompatible, isolateVoice
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AudioSettings()
        mode = try c.decodeIfPresent(StreamMode.self, forKey: .mode) ?? d.mode
        codec = try c.decodeIfPresent(AudioCodec.self, forKey: .codec) ?? d.codec
        bitrateKbps = try c.decodeIfPresent(Int.self, forKey: .bitrateKbps) ?? d.bitrateKbps
        mixdown = try c.decodeIfPresent(Mixdown.self, forKey: .mixdown) ?? d.mixdown
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate)
        gainDB = try c.decodeIfPresent(Double.self, forKey: .gainDB) ?? d.gainDB
        normalization = try c.decodeIfPresent(Normalization.self, forKey: .normalization) ?? d.normalization
        tracks = try c.decodeIfPresent(AudioTrackSelection.self, forKey: .tracks) ?? d.tracks
        selectedTracks = try c.decodeIfPresent([Int].self, forKey: .selectedTracks) ?? d.selectedTracks
        passthroughWhenCompatible = try c.decodeIfPresent(Bool.self, forKey: .passthroughWhenCompatible) ?? d.passthroughWhenCompatible
        isolateVoice = try c.decodeIfPresent(Bool.self, forKey: .isolateVoice) ?? d.isolateVoice
    }

    public init(codec: AudioCodec, bitrateKbps: Int = 192, mixdown: Mixdown = .source) {
        self.codec = codec
        self.bitrateKbps = bitrateKbps
        self.mixdown = mixdown
    }
}

public struct SubtitleStyle: Codable, Sendable, Hashable {
    public var fontName: String = "Helvetica Neue"
    /// Font size as a fraction of output height.
    public var relativeSize: Double = 0.055
    public var textColorHex: String = "#FFFFFF"
    public var outlineWidth: Double = 0.08
    public var backgroundBox: Bool = false
    /// Distance from the bottom edge as a fraction of height.
    public var bottomMargin: Double = 0.06
    public var position: Position = .bottom

    public enum Position: String, Codable, Sendable, CaseIterable { case bottom, top }

    public init() {}
}

public struct SubtitleSettings: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// No subtitles in the output.
        case none
        /// Copy embedded text tracks and embed sidecar .srt/.vtt as soft subtitles.
        case soft
        /// Render one track into the picture.
        case burnIn
    }
    public var mode: Mode = .soft
    /// Index into the combined list (embedded tracks first, then sidecars) used for burn-in.
    public var burnInTrack: Int = 0
    public var style: SubtitleStyle = SubtitleStyle()

    public init(mode: Mode = .soft) { self.mode = mode }
}

public struct CropSettings: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case none
        /// Detect black bars.
        case auto
        case manual
    }
    public var mode: Mode = .none
    /// Pixels in display orientation.
    public var top: Int = 0
    public var bottom: Int = 0
    public var left: Int = 0
    public var right: Int = 0

    public init(mode: Mode = .none, top: Int = 0, bottom: Int = 0, left: Int = 0, right: Int = 0) {
        self.mode = mode
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public var isIdentity: Bool { mode == .none || (mode == .manual && top == 0 && bottom == 0 && left == 0 && right == 0) }
}

public enum Scaler: String, Codable, Sendable, CaseIterable, Hashable {
    case lanczos, bicubic
}

public struct PictureSettings: Codable, Sendable, Hashable {
    /// Additional clockwise rotation in degrees: 0, 90, 180, 270.
    public var rotation: Int = 0
    public var flipHorizontal: Bool = false
    public var flipVertical: Bool = false
    public var crop: CropSettings = CropSettings()
    public var scaler: Scaler = .lanczos

    public init() {}

    public var isIdentity: Bool { rotation % 360 == 0 && !flipHorizontal && !flipVertical && crop.isIdentity }
}

public enum FilterStrength: String, Codable, Sendable, CaseIterable, Hashable {
    case off, light, medium, strong

    public var amount: Double {
        switch self {
        case .off: 0
        case .light: 0.33
        case .medium: 0.66
        case .strong: 1
        }
    }
}

public enum DeinterlaceMode: String, Codable, Sendable, CaseIterable, Hashable {
    case off
    /// Only when the source is flagged as interlaced.
    case auto
    case on
}

public struct FilterSettings: Codable, Sendable, Hashable {
    public var deinterlace: DeinterlaceMode = .auto
    public var denoise: FilterStrength = .off
    public var sharpen: FilterStrength = .off
    public var grayscale: Bool = false

    public init() {}

    public var hasActiveFilters: Bool { denoise != .off || sharpen != .off || grayscale || deinterlace == .on }
}

public struct ImageSettings: Codable, Sendable, Hashable {
    public var format: ContainerFormat = .heic
    /// 0…1 lossy quality.
    public var quality: Double = 0.8
    /// Longest edge in pixels; nil keeps the original.
    public var maxPixelSize: Int? = nil
    public var stripMetadata: Bool = false
    /// Time (seconds) for `.frame` extraction.
    public var frameTime: Double = 0

    public init() {}

    public init(format: ContainerFormat, quality: Double = 0.8, maxPixelSize: Int? = nil) {
        self.format = format
        self.quality = quality
        self.maxPixelSize = maxPixelSize
    }
}

public struct AnimationSettings: Codable, Sendable, Hashable {
    public var format: ContainerFormat = .gif
    public var fps: Double = 12
    public var maxWidth: Int = 640
    public var loopForever: Bool = true
    public var quality: Double = 0.8

    public init() {}

    public init(format: ContainerFormat, fps: Double = 12, maxWidth: Int = 640) {
        self.format = format
        self.fps = fps
        self.maxWidth = maxWidth
    }
}

/// Timeline edits that change how long the output is or how it starts and ends.
public struct EditSettings: Codable, Sendable, Hashable {
    /// Playback speed: 0.25 (slow motion) … 16 (timelapse).
    public var speed: Double = 1
    /// Slow motion: create in-between frames with Apple's frame interpolation instead of repeating frames.
    public var smoothSlowMotion: Bool = true
    /// Fade from / to black (and silence), seconds. 0 = off.
    public var fadeIn: Double = 0
    public var fadeOut: Double = 0

    public init() {}

    public var isIdentity: Bool { speed == 1 && fadeIn == 0 && fadeOut == 0 }
    /// At 4× and faster, sound is dropped: sped-up audio is unpleasant and nobody expects it in a timelapse.
    public var dropsAudio: Bool { speed >= 4 }
}

/// Apple's machine-learning video processing.
public struct EnhanceSettings: Codable, Sendable, Hashable {
    /// AI super-resolution factor: 1 = off, 2 or 4.
    public var upscale: Int = 1
    /// AI frame interpolation up to this frame rate. 0 = off.
    public var frameRateBoost: Double = 0

    public init() {}
}

public struct WatermarkSettings: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case none, text, image }
    public enum Position: String, Codable, Sendable, CaseIterable { case topLeft, topRight, bottomLeft, bottomRight, center }

    public var kind: Kind = .none
    public var text: String = ""
    /// PNG/JPEG bytes (kept small; the app scales logos down before storing them).
    public var imageData: Data? = nil
    public var position: Position = .bottomRight
    /// Width of the watermark as a fraction of the frame width.
    public var size: Double = 0.18
    public var opacity: Double = 0.8

    public init() {}

    public var isActive: Bool {
        switch kind {
        case .none: false
        case .text: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .image: imageData != nil
        }
    }
}

/// Split the finished file into parts (no re-encode; cuts land on keyframes).
public struct SplitSettings: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, CaseIterable { case off, duration, size, chapters }
    public var mode: Mode = .off
    public var minutes: Double = 10
    public var megabytes: Double = 25

    public init() {}
}

public struct ContainerOptions: Codable, Sendable, Hashable {
    /// Put the `moov` atom first (MP4/M4V/M4A).
    public var fastStart: Bool = true
    public var preserveMetadata: Bool = true
    public var preserveChapters: Bool = true

    public init() {}
}

public struct TargetSize: Codable, Sendable, Hashable {
    public var bytes: Int64
    /// Do an upward corrective pass if we land more than 15 % under.
    public var useWholeBudget: Bool = true

    public init(bytes: Int64, useWholeBudget: Bool = true) {
        self.bytes = bytes
        self.useWholeBudget = useWholeBudget
    }

    public static func megabytes(_ mb: Double) -> TargetSize { TargetSize(bytes: Int64(min(max(0, mb), 1e9) * 1_000_000)) }
}

/// The full, serialisable description of how to produce an output.
public struct EncodeSettings: Codable, Sendable, Hashable {
    public var kind: OutputKind = .video
    public var container: ContainerFormat = .mp4
    public var video: VideoSettings = VideoSettings()
    public var audio: AudioSettings = AudioSettings()
    public var subtitles: SubtitleSettings = SubtitleSettings()
    public var picture: PictureSettings = PictureSettings()
    public var filters: FilterSettings = FilterSettings()
    public var image: ImageSettings = ImageSettings()
    public var animation: AnimationSettings = AnimationSettings()
    public var options: ContainerOptions = ContainerOptions()
    public var targetSize: TargetSize? = nil
    /// Allow Apple's software encoders when hardware refuses a configuration.
    public var allowSoftwareEncoder: Bool = false
    /// Smart presets: pick 10-bit HEVC for 10-bit/HDR sources, 8-bit otherwise.
    public var smartBitDepth: Bool = false
    /// "Same as source, smaller": multiply the source bitrate by this factor (0 = off).
    public var sourceBitrateFactor: Double = 0
    public var edit: EditSettings = EditSettings()
    public var enhance: EnhanceSettings = EnhanceSettings()
    public var watermark: WatermarkSettings = WatermarkSettings()
    public var split: SplitSettings = SplitSettings()
    public var contactSheet: ContactSheetSettings = ContactSheetSettings()

    public init() {}

    enum CodingKeys: String, CodingKey {
        case kind, container, video, audio, subtitles, picture, filters, image, animation, options, targetSize
        case allowSoftwareEncoder, smartBitDepth, sourceBitrateFactor, edit, enhance, watermark, split, contactSheet
    }

    /// Missing keys fall back to defaults, so queues and presets saved by older versions keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EncodeSettings()
        kind = try c.decodeIfPresent(OutputKind.self, forKey: .kind) ?? d.kind
        container = try c.decodeIfPresent(ContainerFormat.self, forKey: .container) ?? d.container
        video = try c.decodeIfPresent(VideoSettings.self, forKey: .video) ?? d.video
        audio = try c.decodeIfPresent(AudioSettings.self, forKey: .audio) ?? d.audio
        subtitles = try c.decodeIfPresent(SubtitleSettings.self, forKey: .subtitles) ?? d.subtitles
        picture = try c.decodeIfPresent(PictureSettings.self, forKey: .picture) ?? d.picture
        filters = try c.decodeIfPresent(FilterSettings.self, forKey: .filters) ?? d.filters
        image = try c.decodeIfPresent(ImageSettings.self, forKey: .image) ?? d.image
        animation = try c.decodeIfPresent(AnimationSettings.self, forKey: .animation) ?? d.animation
        options = try c.decodeIfPresent(ContainerOptions.self, forKey: .options) ?? d.options
        targetSize = try c.decodeIfPresent(TargetSize.self, forKey: .targetSize)
        allowSoftwareEncoder = try c.decodeIfPresent(Bool.self, forKey: .allowSoftwareEncoder) ?? d.allowSoftwareEncoder
        smartBitDepth = try c.decodeIfPresent(Bool.self, forKey: .smartBitDepth) ?? d.smartBitDepth
        sourceBitrateFactor = try c.decodeIfPresent(Double.self, forKey: .sourceBitrateFactor) ?? d.sourceBitrateFactor
        edit = try c.decodeIfPresent(EditSettings.self, forKey: .edit) ?? d.edit
        enhance = try c.decodeIfPresent(EnhanceSettings.self, forKey: .enhance) ?? d.enhance
        watermark = try c.decodeIfPresent(WatermarkSettings.self, forKey: .watermark) ?? d.watermark
        split = try c.decodeIfPresent(SplitSettings.self, forKey: .split) ?? d.split
        contactSheet = try c.decodeIfPresent(ContactSheetSettings.self, forKey: .contactSheet) ?? d.contactSheet
        limitToSaneValues()
    }

    /// Preset files can come from anywhere. Numbers no video has would crash the integer maths further on, so they're
    /// brought back into range on load. Everything the app itself can set is inside these ranges.
    private mutating func limitToSaneValues() {
        func limit<T: Comparable>(_ v: inout T, _ r: ClosedRange<T>) { v = min(max(v, r.lowerBound), r.upperBound) }
        limit(&video.rate.bitrateKbps, 0...10_000_000)
        limit(&video.rate.peakMultiplier, 0...1000)
        limit(&video.resolution.width, 2...65536)
        limit(&video.resolution.height, 2...65536)
        limit(&video.resolution.factor, 0.001...100)
        limit(&video.frameRate.fps, 0.1...1000)
        limit(&video.keyframeInterval, 0...86400)
        limit(&audio.bitrateKbps, 0...100_000)
        limit(&audio.gainDB, -200...200)
        if var rate = audio.sampleRate { limit(&rate, 1...1_536_000); audio.sampleRate = rate }
        for side in [\CropSettings.top, \.bottom, \.left, \.right] { limit(&picture.crop[keyPath: side], 0...65536) }
        limit(&picture.rotation, -360...360)
        limit(&animation.fps, 0.1...1000)
        limit(&animation.maxWidth, 1...65536)
        if var side = image.maxPixelSize { limit(&side, 1...1_000_000); image.maxPixelSize = side }
        limit(&image.frameTime, 0...1e9)
        limit(&edit.fadeIn, 0...1e6)
        limit(&edit.fadeOut, 0...1e6)
        limit(&enhance.frameRateBoost, 0...1000)
        limit(&enhance.upscale, 1...4)
        limit(&split.minutes, 0.01...1e6)
        limit(&split.megabytes, 0.01...1e9)
        limit(&sourceBitrateFactor, 0...100)
        if var bytes = targetSize?.bytes { limit(&bytes, 0...1_000_000_000_000_000); targetSize?.bytes = bytes }
    }

    public init(kind: OutputKind, container: ContainerFormat) {
        self.kind = kind
        self.container = container
    }
}

/// A span of source time, in seconds.
public struct TimeSpan: Codable, Sendable, Hashable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double { max(0, end - start) }
}

public struct MetadataEdits: Codable, Sendable, Hashable {
    public var artist: String?
    public var album: String?
    public var year: String?
    public var comment: String?
    /// JPEG/PNG cover art.
    public var artwork: Data?

    public init() {}

    public var isEmpty: Bool { self == MetadataEdits() }
}

/// Per-job edits that are not part of a preset.
public struct JobOverrides: Codable, Sendable, Hashable {
    /// Seconds.
    public var trimStart: Double? = nil
    public var trimEnd: Double? = nil
    /// Re-encode around cut points for frame accuracy instead of snapping to keyframes.
    public var preciseTrim: Bool = false
    public var picture: PictureSettings? = nil
    public var filters: FilterSettings? = nil
    public var gainDB: Double? = nil
    public var quality: Double? = nil
    public var resolution: ResolutionRule? = nil
    public var frameRate: FrameRateRule? = nil
    public var targetSize: TargetSize? = nil
    public var subtitleMode: SubtitleSettings.Mode? = nil
    public var burnInTrack: Int? = nil
    public var audioTracks: [Int]? = nil
    public var metadataTitle: String? = nil
    /// Chapter titles edited by the user (replaces source chapter names by index).
    public var chapterTitles: [String]? = nil
    /// Source-time sections cut out of the middle (seconds).
    public var removedRanges: [TimeSpan]? = nil
    /// Seconds to move the audio: positive = later, negative = earlier.
    public var audioOffset: Double? = nil
    /// Artist, album, cover art… (the title lives in `metadataTitle`).
    public var metadata: MetadataEdits? = nil

    public init() {}

    public var isEmpty: Bool { self == JobOverrides() }
}

extension EncodeSettings {
    /// Applies per-job overrides on top of preset settings.
    public func applying(_ o: JobOverrides) -> EncodeSettings {
        var s = self
        if let p = o.picture { s.picture = p }
        if let f = o.filters { s.filters = f }
        if let g = o.gainDB { s.audio.gainDB = g }
        if let q = o.quality {
            s.video.rate.quality = q
            s.image.quality = q
            s.animation.quality = q
        }
        if let r = o.resolution { s.video.resolution = r }
        if let f = o.frameRate { s.video.frameRate = f }
        if let t = o.targetSize { s.targetSize = t }
        if let m = o.subtitleMode { s.subtitles.mode = m }
        if let b = o.burnInTrack { s.subtitles.burnInTrack = b }
        if let a = o.audioTracks {
            s.audio.tracks = .selected
            s.audio.selectedTracks = a
        }
        return s
    }
}

/// Named quality levels for the toolbar's Quality mode. `.preset` keeps each preset's own tuning.
public enum QualityTier: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case preset, maximum, high, medium, low, smallest

    public var id: String { rawValue }

    /// Constant-quality value (0…1) for VideoToolbox and lossy image encoders. nil = keep the preset's.
    public var quality: Double? {
        switch self {
        case .preset: nil
        case .maximum: 0.92
        case .high: 0.78
        case .medium: 0.65
        case .low: 0.52
        case .smallest: 0.40
        }
    }

    public var displayName: String {
        switch self {
        case .preset: "Preset default"
        case .maximum: "Maximum"
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        case .smallest: "Smallest file"
        }
    }

    public var detail: String {
        switch self {
        case .preset: "Each preset's own balance of size and quality."
        case .maximum: "Visually lossless. Largest files."
        case .high: "Excellent quality, noticeably smaller."
        case .medium: "Great for sharing and everyday viewing."
        case .low: "Small files, some softness in detail."
        case .smallest: "As small as possible; best for previews."
        }
    }

    public var symbol: String {
        switch self {
        case .preset: "slider.horizontal.3"
        case .maximum: "gauge.with.dots.needle.100percent"
        case .high: "gauge.with.dots.needle.67percent"
        case .medium: "gauge.with.dots.needle.50percent"
        case .low: "gauge.with.dots.needle.33percent"
        case .smallest: "gauge.with.dots.needle.0percent"
        }
    }
}
