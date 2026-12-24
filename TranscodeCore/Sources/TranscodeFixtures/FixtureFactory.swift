import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import TranscodeCore
import UniformTypeIdentifiers

/// Synthesises small test media with AVFoundation (no binary fixtures in git).
public enum FixtureFactory {
    public struct VideoSpec: Sendable {
        public var width = 1920
        public var height = 1080
        public var fps: Double = 30
        public var duration: Double = 2
        public var codec: AVVideoCodecType = .h264
        public var tenBit = false
        public var hlg = false
        public var transform: CGAffineTransform = .identity
        public var variableFrameRate = false
        public var audioTracks = 1
        public var chapters: [ChapterInfo] = []
        public var subtitles: [SubtitleCue] = []
        public var fileType: AVFileType = .mp4
        public var bitrate: Int? = nil
        /// Per-pixel random noise amplitude (0 = clean synthetic picture, 0.06 = heavy grain).
        public var noise: Double = 0.06

        public init() {}
    }

    public static func makeVideo(at url: URL, spec: VideoSpec) async throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".partial-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: tmp)
        try await writeVideo(at: tmp, spec: spec)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
    }

    static func writeVideo(at url: URL, spec: VideoSpec) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: spec.fileType)
        var props: [String: Any] = [:]
        if spec.codec == .h264 || spec.codec == .hevc {
            props[AVVideoExpectedSourceFrameRateKey] = spec.fps
            props[AVVideoMaxKeyFrameIntervalKey] = Int(spec.fps)
            if let b = spec.bitrate { props[AVVideoAverageBitRateKey] = b }
            if spec.tenBit { props[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: spec.codec,
            AVVideoWidthKey: spec.width,
            AVVideoHeightKey: spec.height,
        ]
        if !props.isEmpty { settings[AVVideoCompressionPropertiesKey] = props }
        if spec.hlg {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        } else {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = spec.transform
        let pixelFormat = spec.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: spec.width,
            kCVPixelBufferHeightKey as String: spec.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)

        var audioInputs: [AVAssetWriterInput] = []
        for i in 0..<spec.audioTracks {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
            a.expectsMediaDataInRealTime = false
            a.languageCode = i == 0 ? "en" : "fr"
            writer.add(a)
            audioInputs.append(a)
        }
        if audioInputs.count > 1 {
            writer.add(AVAssetWriterInputGroup(inputs: audioInputs, defaultInput: audioInputs[0]))
        }

        var subInput: AVAssetWriterInput?
        var subSamples: [CMSampleBuffer] = []
        if !spec.subtitles.isEmpty, let fd = TX3G.formatDescription(width: spec.width, height: spec.height / 6) {
            let s = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: fd)
            s.languageCode = "en"
            writer.add(s)
            subInput = s
            subSamples = TX3G.samples(for: spec.subtitles, duration: spec.duration, offset: 0, format: fd)
        }

        var chapterInput: AVAssetWriterInput?
        var chapterSamples: [CMSampleBuffer] = []
        if !spec.chapters.isEmpty, let fd = ChapterWriter.formatDescription() {
            let c = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: fd)
            c.marksOutputTrackAsEnabled = false
            writer.add(c)
            input.addTrackAssociation(withTrackOf: c, type: AVAssetTrack.AssociationType.chapterList.rawValue)
            chapterInput = c
            chapterSamples = ChapterWriter.samples(spec.chapters, offset: 0, outputDuration: spec.duration, sessionStart: 0, format: fd)
        }

        guard writer.startWriting() else { throw writer.error ?? TranscodeError.writerFailed("fixture") }
        writer.startSession(atSourceTime: .zero)

        // Frame timestamps (VFR alternates short/long gaps).
        var times: [CMTime] = []
        var t = 0.0
        var i = 0
        while t < spec.duration - 1e-6 {
            times.append(CMTime(seconds: t, preferredTimescale: 600))
            let base = 1 / spec.fps
            t += spec.variableFrameRate ? (i % 3 == 0 ? base * 2 : base * 0.5) : base
            i += 1
        }

        let ctx = CIContext()
        let colorSpace = spec.hlg ? CGColorSpace(name: CGColorSpace.itur_2100_HLG)! : CGColorSpace(name: CGColorSpace.itur_709)!
        var frameIndex = 0
        let videoTrack = InterleavedTrack(input: input, peek: {
            frameIndex < times.count ? times[frameIndex].seconds : nil
        }, append: {
            guard let pool = adaptor.pixelBufferPool else { throw TranscodeError.writerFailed("no pool") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw TranscodeError.writerFailed("no buffer") }
            if spec.hlg {
                CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            }
            ctx.render(testPattern(width: spec.width, height: spec.height, frame: frameIndex, noise: spec.noise), to: pb,
                       bounds: CGRect(x: 0, y: 0, width: spec.width, height: spec.height), colorSpace: colorSpace)
            if !adaptor.append(pb, withPresentationTime: times[frameIndex]) { throw writer.error ?? TranscodeError.writerFailed("append") }
            frameIndex += 1
        })
        var tracks = [videoTrack]
        for (n, a) in audioInputs.enumerated() {
            tracks.append(InterleavedTrack(input: a, samples: toneSamples(duration: spec.duration, frequency: n == 0 ? 440 : 660)))
        }
        if let subInput { tracks.append(InterleavedTrack(input: subInput, samples: subSamples)) }
        if let chapterInput { tracks.append(InterleavedTrack(input: chapterInput, samples: chapterSamples)) }
        try await InterleavedTrack.writeAll(tracks)

        writer.endSession(atSourceTime: CMTime(seconds: spec.duration, preferredTimescale: 600))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? TranscodeError.writerFailed("fixture finish") }
    }

    /// Moving gradient + bars + frame counter area; varied enough to exercise encoders.
    static func testPattern(width: Int, height: Int, frame: Int, noise noiseAmount: Double = 0.06) -> CIImage {
        let w = CGFloat(width), h = CGFloat(height)
        let phase = CGFloat(frame % 120) / 120
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: w * phase, y: 0), "inputPoint1": CIVector(x: w * (1 - phase), y: h),
            "inputColor0": CIColor(red: 0.37, green: 0.42, blue: 0.82), "inputColor1": CIColor(red: 0.95, green: 0.6, blue: 0.2),
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        var img = gradient
        let colors: [CIColor] = [.white, .yellow, .cyan, .green, .magenta, .red, .blue, .black]
        for (i, c) in colors.enumerated() {
            let bar = CIImage(color: c).cropped(to: CGRect(x: w * CGFloat(i) / 8, y: h * 0.7, width: w / 8, height: h * 0.15))
            img = bar.composited(over: img)
        }
        let box = CIImage(color: CIColor(red: 1, green: 1, blue: 1))
            .cropped(to: CGRect(x: (w - h * 0.1) * phase, y: h * 0.2, width: h * 0.1, height: h * 0.1))
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!
            .transformed(by: CGAffineTransform(translationX: CGFloat(frame * 7), y: 0))
            .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: noiseAmount)])
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        return noise.composited(over: box.composited(over: img))
    }

    static func toneSamples(duration: Double, frequency: Double) -> [CMSampleBuffer] {
        let rate = 48_000.0
        let total = Int(rate * duration)
        let chunk = 4096
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var fd: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        guard let fd else { return [] }
        var out: [CMSampleBuffer] = []
        var pos = 0
        while pos < total {
            let n = min(chunk, total - pos)
            var samples = [Float](repeating: 0, count: n * 2)
            for i in 0..<n {
                let v = Float(sin(2 * .pi * frequency * Double(pos + i) / rate) * 0.25)
                samples[i * 2] = v
                samples[i * 2 + 1] = v
            }
            var block: CMBlockBuffer?
            let bytes = n * 8
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block)
            guard let block else { break }
            samples.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
            }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: n,
                presentationTimeStamp: CMTime(value: CMTimeValue(pos), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &sample)
            if let sample { out.append(sample) }
            pos += n
        }
        return out
    }

    public static func makeAudio(at url: URL, fileType: AVFileType, formatID: AudioFormatID, duration: Double = 2) async throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".partial-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: tmp)
        let writer = try AVAssetWriter(outputURL: tmp, fileType: fileType)
        var settings: [String: Any] = [AVFormatIDKey: formatID, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2]
        if formatID == kAudioFormatMPEG4AAC { settings[AVEncoderBitRateKey] = 192_000 }
        if formatID == kAudioFormatAppleLossless { settings[AVEncoderBitDepthHintKey] = 16 }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        try await InterleavedTrack.writeAll([InterleavedTrack(input: input, samples: toneSamples(duration: duration, frequency: 523))])
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? TranscodeError.writerFailed("audio fixture") }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
    }

    public static func makeImage(at url: URL, type: UTType, width: Int = 1600, height: Int = 1200) throws {
        let img = testPattern(width: width, height: height, frame: 17)
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
        else { throw TranscodeError.imageFailed("fixture") }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Transcode fixture"],
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw TranscodeError.imageFailed("fixture finalize") }
    }

    /// The canonical fixture set described in the spec (§8).
    public struct Set: Sendable {
        public let directory: URL
        public var h264_1080: URL { directory.appendingPathComponent("h264-1080p.mp4") }
        public var hevcHLG: URL { directory.appendingPathComponent("hevc-10bit-hlg.mov") }
        public var prores: URL { directory.appendingPathComponent("prores.mov") }
        public var rotated: URL { directory.appendingPathComponent("rotated-portrait.mov") }
        public var vfr: URL { directory.appendingPathComponent("vfr.mp4") }
        public var rich: URL { directory.appendingPathComponent("rich-2audio-chapters-subs.m4v") }
        public var aac: URL { directory.appendingPathComponent("audio.m4a") }
        public var alac: URL { directory.appendingPathComponent("audio-alac.m4a") }
        public var heic: URL { directory.appendingPathComponent("image.heic") }
        public var jpeg: URL { directory.appendingPathComponent("image.jpg") }
        public var png: URL { directory.appendingPathComponent("image.png") }
        /// Random bytes behind an EBML header: a damaged MKV.
        public var mkv: URL { directory.appendingPathComponent("damaged.mkv") }
        /// A container neither macOS nor Transcode reads.
        public var wmv: URL { directory.appendingPathComponent("unsupported.wmv") }
        public var srt: URL { directory.appendingPathComponent("h264-1080p.srt") }

        public var all: [URL] { [h264_1080, hevcHLG, prores, rotated, vfr, rich, aac, alac, heic, jpeg, png, mkv, wmv, srt] }
    }

    public static func makeStandardSet(in directory: URL) async throws -> Set {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let set = Set(directory: directory)
        let fm = FileManager.default
        func need(_ url: URL) -> Bool {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            return size < 64
        }

        if need(set.h264_1080) {
            var s = VideoSpec()
            s.bitrate = 12_000_000
            try await makeVideo(at: set.h264_1080, spec: s)
        }
        if need(set.hevcHLG) {
            var s = VideoSpec()
            s.codec = .hevc
            s.tenBit = true
            s.hlg = true
            s.fileType = .mov
            try await makeVideo(at: set.hevcHLG, spec: s)
        }
        if need(set.prores) {
            var s = VideoSpec()
            s.codec = .proRes422
            s.width = 1280
            s.height = 720
            s.fileType = .mov
            s.duration = 1
            try await makeVideo(at: set.prores, spec: s)
        }
        if need(set.rotated) {
            var s = VideoSpec()
            s.width = 1280
            s.height = 720
            s.fileType = .mov
            s.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 720, ty: 0)
            try await makeVideo(at: set.rotated, spec: s)
        }
        if need(set.vfr) {
            var s = VideoSpec()
            s.width = 1280
            s.height = 720
            s.variableFrameRate = true
            try await makeVideo(at: set.vfr, spec: s)
        }
        if need(set.rich) {
            var s = VideoSpec()
            s.width = 1280
            s.height = 720
            s.fileType = .m4v
            s.duration = 3
            s.audioTracks = 2
            s.chapters = [ChapterInfo(title: "Opening", start: 0, duration: 1),
                          ChapterInfo(title: "Middle", start: 1, duration: 1),
                          ChapterInfo(title: "Ending", start: 2, duration: 1)]
            s.subtitles = [SubtitleCue(start: 0.2, end: 1.2, text: "Hello there"),
                           SubtitleCue(start: 1.5, end: 2.6, text: "General Kenobi")]
            try await makeVideo(at: set.rich, spec: s)
        }
        if need(set.aac) { try await makeAudio(at: set.aac, fileType: .m4a, formatID: kAudioFormatMPEG4AAC) }
        if need(set.alac) { try await makeAudio(at: set.alac, fileType: .m4a, formatID: kAudioFormatAppleLossless) }
        if need(set.heic) { try makeImage(at: set.heic, type: .heic) }
        if need(set.jpeg) { try makeImage(at: set.jpeg, type: .jpeg) }
        if need(set.png) { try makeImage(at: set.png, type: .png, width: 800, height: 600) }
        if need(set.mkv) {
            var bytes = [UInt8](repeating: 0, count: 4096)
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
            bytes.replaceSubrange(0..<4, with: [0x1A, 0x45, 0xDF, 0xA3]) // EBML magic
            try Data(bytes).write(to: set.mkv)
        }
        if need(set.wmv) {
            // ASF header GUID, then noise.
            var bytes: [UInt8] = [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C]
            bytes += (0..<4080).map { _ in UInt8.random(in: 0...255) }
            try Data(bytes).write(to: set.wmv)
        }
        if need(set.srt) {
            try """
            1
            00:00:00,300 --> 00:00:01,200
            Sidecar line one

            2
            00:00:01,400 --> 00:00:01,900
            <i>Sidecar</i> line two

            """.write(to: set.srt, atomically: true, encoding: .utf8)
        }
        return set
    }
}

/// Writes several inputs in timestamp order so AVAssetWriter's interleaving never stalls.
final class InterleavedTrack {
    let input: AVAssetWriterInput
    let peek: () -> Double?
    let append: () throws -> Void
    var finished = false

    init(input: AVAssetWriterInput, peek: @escaping () -> Double?, append: @escaping () throws -> Void) {
        self.input = input
        self.peek = peek
        self.append = append
    }

    convenience init(input: AVAssetWriterInput, samples: [CMSampleBuffer]) {
        var index = 0
        self.init(input: input, peek: {
            index < samples.count ? CMSampleBufferGetPresentationTimeStamp(samples[index]).seconds : nil
        }, append: {
            input.append(samples[index])
            index += 1
        })
    }

    static func writeAll(_ tracks: [InterleavedTrack]) async throws {
        var stalls = 0
        while tracks.contains(where: { !$0.finished }) {
            var progressed = false
            for t in tracks where !t.finished {
                guard let next = t.peek() else {
                    t.input.markAsFinished()
                    t.finished = true
                    progressed = true
                    continue
                }
                // Only the track with the earliest pending sample (or anything within 0.5 s of it) may advance.
                let earliest = tracks.compactMap { $0.finished ? nil : $0.peek() }.min() ?? next
                // After about 0.1 s without progress the window opens: the encoder can hold more than 0.5 s of video
                // while the writer waits for the other track, and neither would ever move again.
                if t.input.isReadyForMoreMediaData && (next <= earliest + 0.5 || stalls > 200) {
                    try t.append()
                    progressed = true
                }
            }
            if !progressed {
                stalls += 1
                if stalls % 2000 == 0, ProcessInfo.processInfo.environment["FIXTURE_DEBUG"] != nil {
                    let state = tracks.map { "\($0.input.mediaType.rawValue):\($0.finished ? "done" : String(format: "%.2f", $0.peek() ?? -1)) ready=\($0.input.isReadyForMoreMediaData)" }
                    print("stall:", state.joined(separator: " | "))
                }
                try await Task.sleep(nanoseconds: 500_000)
            } else { stalls = 0 }
        }
    }
}
