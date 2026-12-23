import Foundation

/// The bitrate solver behind "Make it under N MB" (spec §5.5). Pure and deterministic so it can be property-tested.
public enum SizeTargeting {
    public struct Input: Sendable, Hashable {
        public var targetBytes: Int64
        public var duration: Double
        public var sourceWidth: Int
        public var sourceHeight: Int
        public var sourceFPS: Double
        public var hasAudio: Bool
        public var sourceAudioIsAAC: Bool
        public var sourceAudioKbps: Double
        public var hevcAvailable: Bool
        public var preferH264: Bool
        /// Source video bitrate in kb/s (0 = unknown). The plan never exceeds it.
        public var sourceVideoKbps: Double = 0
        /// Learned actual/predicted ratio for the chosen codec (≥ 0.5, ≤ 2).
        public var correction: Double

        public init(targetBytes: Int64, duration: Double, sourceWidth: Int, sourceHeight: Int, sourceFPS: Double,
                    hasAudio: Bool = true, sourceAudioIsAAC: Bool = false, sourceAudioKbps: Double = 0,
                    hevcAvailable: Bool = true, preferH264: Bool = false, correction: Double = 1) {
            self.targetBytes = targetBytes
            self.duration = duration
            self.sourceWidth = sourceWidth
            self.sourceHeight = sourceHeight
            self.sourceFPS = sourceFPS
            self.hasAudio = hasAudio
            self.sourceAudioIsAAC = sourceAudioIsAAC
            self.sourceAudioKbps = sourceAudioKbps
            self.hevcAvailable = hevcAvailable
            self.preferH264 = preferH264
            self.correction = correction
        }
    }

    public struct Plan: Sendable, Hashable {
        public var codec: VideoCodec
        public var width: Int
        public var height: Int
        public var fps: Double
        public var videoKbps: Int
        public var audioKbps: Int
        public var audioCodec: AudioCodec
        public var audioPassthrough: Bool
        public var predictedBytes: Int64
        public var bitsPerPixel: Double
        /// Even the smallest rung falls below the quality floor.
        public var isRough: Bool
        /// The budget was bigger than the video needs; the bitrate was capped instead of inflating the file.
        public var isCapped: Bool = false

        public var summary: String {
            let res = "\(min(width, height))p"
            let fpsText = fps.rounded() == fps ? "\(Int(fps)) fps" : String(format: "%.2f fps", fps)
            let mbps = Double(videoKbps) / 1000
            let rate = mbps >= 1 ? String(format: "~%.1f Mb/s", mbps) : "~\(videoKbps) kb/s"
            let base = "\(res) · \(fpsText) · \(codec.shortName) · \(rate)"
            return isCapped ? base + " · already smaller than the limit, full quality kept" : base
        }
    }

    /// Fractional overhead of the container (moov, sample tables, fast-start).
    public static let overheadFraction = 0.015
    public static let overheadFixedBytes = 200_000.0
    /// Safety margin applied to the target (encoders overshoot a little).
    public static let safety = 0.965

    /// Bits per pixel beyond which extra bitrate buys nothing visible.
    public static func bppCeiling(_ codec: VideoCodec) -> Double {
        switch codec {
        case .hevc: 0.12
        case .av1: 0.10
        default: 0.18
        }
    }

    public static func bppFloor(_ codec: VideoCodec) -> Double {
        switch codec {
        case .hevc: 0.045
        case .av1: 0.035
        default: 0.07
        }
    }

    static let ladder = [2160, 1440, 1080, 720, 540, 480, 360]

    public static func overhead(for targetBytes: Int64) -> Double {
        Double(targetBytes) * overheadFraction + overheadFixedBytes
    }

    public static func plan(_ input: Input) throws -> Plan {
        let d = max(0.1, input.duration)
        let target = Double(input.targetBytes)
        let totalKbps = target * 8 / d / 1000

        // 1. Audio first.
        var audioKbps = 0
        var audioCodec = AudioCodec.aac
        var passthrough = false
        if input.hasAudio {
            if input.sourceAudioIsAAC && input.sourceAudioKbps > 0 && input.sourceAudioKbps <= 192_000
                && input.sourceAudioKbps / 1000 < totalKbps * 0.1 {
                passthrough = true
                audioKbps = Int((input.sourceAudioKbps / 1000).rounded(.up))
            } else if totalKbps < 160 {
                audioKbps = 32
                audioCodec = .heAAC
            } else if totalKbps < 250 {
                audioKbps = 48
                audioCodec = .heAAC
            } else if totalKbps < 500 {
                audioKbps = 64
                audioCodec = .heAAC
            } else if totalKbps < 1_000 {
                audioKbps = 96
            } else {
                audioKbps = 128
            }
        }
        let audioBytes = Double(audioKbps) * 1000 / 8 * d
        let o = overhead(for: input.targetBytes)
        let videoBytes = target * safety - audioBytes - o
        guard videoBytes > 0 else {
            throw TranscodeError.targetTooSmall(
                "This target is too small for a video this long. Trim it, or raise the target.")
        }
        let correction = max(0.5, min(2, input.correction))
        let videoKbps = Int((videoBytes * 8 / d / 1000 / correction).rounded(.down))
        guard videoKbps >= 40 else {
            throw TranscodeError.targetTooSmall(
                "This video is too long for that size. Trim it, or raise the target.")
        }

        // 2. Codec.
        let codec: VideoCodec = input.hevcAvailable && !input.preferH264 ? .hevc : .h264
        let floor = bppFloor(codec)

        // 3. Resolution / fps ladder.
        let srcShort = max(2, min(input.sourceWidth, input.sourceHeight))
        let srcLong = max(2, max(input.sourceWidth, input.sourceHeight))
        let portrait = input.sourceHeight > input.sourceWidth
        var rungs = ladder.filter { $0 < srcShort }
        rungs.insert(srcShort, at: 0)
        let srcFPS = input.sourceFPS > 0 ? input.sourceFPS : 30
        var fpsOptions = [srcFPS]
        if srcFPS > 31 { fpsOptions.append(srcFPS / 2 >= 24 ? srcFPS / 2 : 30) }

        func dims(short: Int) -> (Int, Int) {
            let long = even(Double(srcLong) * Double(short) / Double(srcShort))
            let s = even(Double(short))
            return portrait ? (s, long) : (long, s)
        }

        var chosen: (Int, Int, Double, Double)?
        outer: for short in rungs {
            for fps in fpsOptions {
                let (w, h) = dims(short: short)
                let bpp = Double(videoKbps) * 1000 / (Double(w * h) * fps)
                if bpp >= floor {
                    chosen = (w, h, fps, bpp)
                    break outer
                }
            }
        }
        var rough = false
        if chosen == nil {
            rough = true
            let (w, h) = dims(short: min(srcShort, 360))
            let fps = fpsOptions.last ?? srcFPS
            chosen = (w, h, fps, Double(videoKbps) * 1000 / (Double(w * h) * fps))
        }
        var (w, h, fps, bpp) = chosen!
        // A target is a ceiling, not a goal: never inflate past what the picture needs or the source had.
        var kbps = videoKbps
        let ceiling = Int(bppCeiling(codec) * Double(w * h) * fps / 1000)
        var capped = false
        if kbps > ceiling { kbps = ceiling; capped = true }
        if input.sourceVideoKbps > 0, Double(kbps) > input.sourceVideoKbps * 1.05 {
            kbps = max(200, Int(input.sourceVideoKbps * 1.05))
            capped = true
        }
        bpp = Double(kbps) * 1000 / (Double(w * h) * fps)
        let predicted = Int64((Double(kbps + audioKbps) * 1000 / 8 * d + o).rounded())
        var plan = Plan(codec: codec, width: w, height: h, fps: fps, videoKbps: kbps, audioKbps: audioKbps,
                        audioCodec: audioCodec, audioPassthrough: passthrough, predictedBytes: predicted,
                        bitsPerPixel: bpp, isRough: rough)
        plan.isCapped = capped
        return plan
    }

    /// One corrective pass: scale the bitrate by how far off we landed.
    public static func correctedKbps(current: Int, target: Int64, actual: Int64) -> Int {
        guard actual > 0 else { return current }
        let ratio = Double(target) / Double(actual)
        return max(40, Int((Double(current) * ratio * 0.97).rounded(.down)))
    }

    /// Audio-only target: solve the bitrate directly.
    public static func audioKbps(targetBytes: Int64, duration: Double) throws -> (Int, AudioCodec) {
        let d = max(0.1, duration)
        let bytes = Double(targetBytes) * safety - overhead(for: targetBytes) * 0.25
        let kbps = Int((bytes * 8 / d / 1000).rounded(.down))
        guard kbps >= 16 else {
            throw TranscodeError.targetTooSmall("This recording is too long for that size. Trim it, or raise the target.")
        }
        if kbps < 64 { return (max(24, kbps), .heAAC) }
        return (min(320, kbps), .aac)
    }

    static func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
}

/// Persists actual/predicted ratios per codec so the overhead estimate improves over time.
public struct SizeCorrectionStore: @unchecked Sendable {
    let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func correction(for codec: VideoCodec) -> Double {
        let v = defaults.double(forKey: "sizeCorrection.\(codec.rawValue)")
        return v == 0 ? 1 : v
    }

    public func record(codec: VideoCodec, predicted: Int64, actual: Int64) {
        guard predicted > 0, actual > 0 else { return }
        let ratio = max(0.5, min(2, Double(actual) / Double(predicted)))
        let old = correction(for: codec)
        defaults.set(old * 0.7 + ratio * 0.3, forKey: "sizeCorrection.\(codec.rawValue)")
    }
}
