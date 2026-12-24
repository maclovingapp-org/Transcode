import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Testing
@testable import TranscodeCore
import TranscodeFixtures

@Suite("Edits: cuts, speed, sync, fades, watermark, metadata", .serialized)
struct EditTests {
    func run(_ source: URL, overrides: JobOverrides = JobOverrides(), name: String = #function,
             _ configure: (inout EncodeSettings) -> Void = { _ in }) async throws -> JobResult {
        var preset = TestEnv.preset("smart-hevc")
        configure(&preset.settings)
        return try await TestEnv.run([source], preset: preset, overrides: overrides, name: name)
    }

    func audioDuration(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        guard let t = try await asset.loadTracks(withMediaType: .audio).first else { return 0 }
        return try await t.load(.timeRange).duration.seconds
    }

    /// Mean luma (0…1) of the frame at `t`.
    func brightness(_ url: URL, at t: Double) async throws -> Double {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let cg = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
        let ci = CIImage(cgImage: cg)
        let avg = ci.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
        var px = [UInt8](repeating: 0, count: 4)
        CIContext().render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        return (Double(px[0]) * 0.2126 + Double(px[1]) * 0.7152 + Double(px[2]) * 0.0722) / 255
    }

    @Test("2× speed halves the length, keeps 30 fps and the sound")
    func doubleSpeed() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await run(f.h264_1080) { $0.edit.speed = 2 }
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 1) < 0.08, "\(o.duration)")
        #expect(abs(try await o.frameCount() - 30) <= 2)
        #expect(abs(try await audioDuration(r.outputURL) - 1) < 0.08)
    }

    @Test("Half speed doubles the length")
    func slowMotion() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await run(f.h264_1080) { $0.edit.speed = 0.5; $0.edit.smoothSlowMotion = false }
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 4) < 0.1)
        #expect(abs(try await audioDuration(r.outputURL) - 4) < 0.1)
    }

    @Test("8× timelapse drops the sound")
    func timelapse() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await run(f.h264_1080) { $0.edit.speed = 8 }
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 0.25) < 0.06)
        #expect(o.audio.isEmpty)
    }

    @Test("Removing a section shortens the file by exactly that much")
    func cut() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.removedRanges = [TimeSpan(start: 0.5, end: 1.0)]
        let r = try await run(f.h264_1080, overrides: o)
        let p = try await OutputProbe(r.outputURL)
        #expect(abs(p.duration - 1.5) < 0.08)
        #expect(abs(try await p.frameCount() - 45) <= 2)
        #expect(abs(try await audioDuration(r.outputURL) - 1.5) < 0.08)
    }

    @Test("Trim plus a cut plus speed combine")
    func combined() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.trimStart = 0.2
        o.trimEnd = 1.8
        o.removedRanges = [TimeSpan(start: 0.6, end: 1.0)]
        let r = try await run(f.h264_1080, overrides: o) { $0.edit.speed = 1.5 }
        #expect(abs(try await OutputProbe(r.outputURL).duration - 1.2 / 1.5) < 0.08)
    }

    @Test("Audio sync moves the sound later by the offset")
    func audioOffset() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.audioOffset = 0.3
        let r = try await run(f.h264_1080, overrides: o)
        let asset = AVURLAsset(url: r.outputURL)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        // The shifted audio starts with ~0.3 s of nothing (an empty edit or silence) and keeps the same length.
        let segments = try await audio.load(.segments)
        let start = segments.first { !$0.isEmpty }?.timeMapping.target.start.seconds ?? 0
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                                                                          AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                                                                          AVNumberOfChannelsKey: 1, AVSampleRateKey: 48000])
        reader.add(out)
        reader.startReading()
        var firstLoud: Double?
        while firstLoud == nil, let s = out.copyNextSampleBuffer(), let b = CMSampleBufferGetDataBuffer(s) {
            let n = CMBlockBufferGetDataLength(b) / 4
            var v = [Float](repeating: 0, count: n)
            _ = v.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
            if let i = v.firstIndex(where: { abs($0) > 0.01 }) {
                firstLoud = CMSampleBufferGetPresentationTimeStamp(s).seconds + Double(i) / 48000
            }
        }
        let audible = max(start, firstLoud ?? 0)
        #expect(audible > 0.25 && audible < 0.4, "audio starts at \(audible)")
    }

    @Test("Fade in starts from black, fade out ends in black")
    func fadeIn() async throws {
        let f = try await FixtureCache.shared.get()
        let faded = try await run(f.h264_1080) { $0.edit.fadeIn = 1; $0.edit.fadeOut = 0.5 }
        let start = try await brightness(faded.outputURL, at: 0)
        let half = try await brightness(faded.outputURL, at: 0.5)
        let full = try await brightness(faded.outputURL, at: 1.3)
        let end = try await brightness(faded.outputURL, at: 1.97)
        #expect(start < 0.03, "first frame \(start)")
        #expect(half > full * 0.3 && half < full * 0.7, "halfway \(half) vs \(full)")
        #expect(end < full * 0.2, "last frame \(end) vs \(full)")
    }

    @Test("A text watermark appears in its corner only")
    func watermark() async throws {
        let f = try await FixtureCache.shared.get()
        // Same processing path for both: an invisible watermark vs a visible one.
        let plain = try await run(f.h264_1080, name: "wmPlain") {
            $0.watermark.kind = .text
            $0.watermark.text = "TRANSCODE"
            $0.watermark.opacity = 0
        }
        let marked = try await run(f.h264_1080) {
            $0.watermark.kind = .text
            $0.watermark.text = "TRANSCODE"
            $0.watermark.position = .bottomRight
            $0.watermark.opacity = 1
        }
        let gen1 = AVAssetImageGenerator(asset: AVURLAsset(url: plain.outputURL))
        let gen2 = AVAssetImageGenerator(asset: AVURLAsset(url: marked.outputURL))
        let a = CIImage(cgImage: try await gen1.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image)
        let b = CIImage(cgImage: try await gen2.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image)
        func diff(_ rect: CGRect, _ filter: String) -> Double {
            let d = b.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: a])
                .applyingFilter(filter, parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
            var px = [UInt8](repeating: 0, count: 4)
            CIContext().render(d, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            return Double(px.prefix(3).max() ?? 0) / 255
        }
        let w = a.extent.width, h = a.extent.height
        #expect(diff(CGRect(x: w * 0.7, y: 0, width: w * 0.3, height: h * 0.2), "CIAreaMaximum") > 0.4) // bottom-right
        #expect(diff(CGRect(x: 0, y: h * 0.6, width: w * 0.4, height: h * 0.4), "CIAreaAverage") < 0.02) // top-left untouched
    }

    @Test("Artist, album and cover art are written")
    func metadata() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        var m = MetadataEdits()
        m.artist = "The Artist"
        m.album = "The Album"
        m.artwork = Watermark.text("ART", fontSize: 60).flatMap { cg -> Data? in
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, cg, nil)
            return CGImageDestinationFinalize(dest) ? data as Data : nil
        }
        o.metadata = m
        o.metadataTitle = "The Title"
        let r = try await run(f.h264_1080, overrides: o)
        let items = try await AVURLAsset(url: r.outputURL).load(.commonMetadata)
        func value(_ key: AVMetadataKey) async -> Any? { try? await items.first { $0.commonKey == key }?.load(.value) }
        #expect(await value(.commonKeyArtist) as? String == "The Artist")
        #expect(await value(.commonKeyAlbumName) as? String == "The Album")
        #expect(await value(.commonKeyTitle) as? String == "The Title")
        #expect((await value(.commonKeyArtwork) as? Data)?.isEmpty == false)
    }

    @Test("Edit plan maps time, chapters and cues")
    func editPlan() throws {
        var e = EditSettings()
        e.speed = 2
        let plan = try #require(EditPlan.resolve(settings: e, trimStart: 1, trimEnd: 9, removed: [TimeSpan(start: 3, end: 5)],
                                                 audioOffset: nil, duration: 10))
        #expect(plan.keep == [TimeSpan(start: 1, end: 3), TimeSpan(start: 5, end: 9)])
        #expect(plan.outputDuration == 3)
        #expect(plan.outputTime(2) == 0.5)
        #expect(plan.outputTime(4) == 1) // inside the cut → start of the next part
        #expect(plan.outputTime(6) == 1.5)
        let chapters = plan.map(chapters: [ChapterInfo(title: "A", start: 0, duration: 4), ChapterInfo(title: "B", start: 4, duration: 3),
                                           ChapterInfo(title: "C", start: 7, duration: 3)])
        #expect(chapters.map(\.title) == ["A", "B", "C"])
        #expect(chapters.map(\.start) == [0, 1, 2])
        let cues = plan.map(cues: [SubtitleCue(start: 2.5, end: 5.5, text: "x")])
        #expect(cues.map { [$0.start, $0.end] } == [[0.75, 1], [1, 1.25]])
        #expect(EditPlan.resolve(settings: EditSettings(), trimStart: nil, trimEnd: nil, removed: nil, audioOffset: nil, duration: 10) == nil)
    }
}

@Suite("AI enhancements through the pipeline", .serialized)
struct AIPipelineTests {
    static var caps: Capabilities { TestEnv.caps }

    func small() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-960x540.mp4")
        if !FileManager.default.fileExists(atPath: url.path) {
            var spec = FixtureFactory.VideoSpec()
            spec.width = 960
            spec.height = 540
            spec.duration = 1
            try await FixtureFactory.makeVideo(at: url, spec: spec)
        }
        return url
    }

    func run(_ source: URL, name: String = #function, _ configure: (inout EncodeSettings) -> Void) async throws -> JobResult {
        var preset = TestEnv.preset("smart-hevc")
        configure(&preset.settings)
        return try await TestEnv.run([source], preset: preset, name: name)
    }

    @Test("AI upscale 2× doubles the size", .enabled(if: caps.superResolutionScales.contains(2)))
    func upscale() async throws {
        let r = try await run(try await small()) { $0.enhance.upscale = 2 }
        let o = try await OutputProbe(r.outputURL)
        #expect(o.dimensions?.width == 1920 && o.dimensions?.height == 1080)
        #expect(abs(try await o.frameCount() - 30) <= 1)
    }

    @Test("Smooth slow motion fills in frames", .enabled(if: caps.frameInterpolation))
    func smoothSlowMotion() async throws {
        let source = try await small()
        let r = try await run(source) { $0.edit.speed = 0.5; $0.edit.smoothSlowMotion = true }
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 2) < 0.1)
        #expect(try await o.frameCount() >= 55, "half speed at 30 fps should be ~60 frames, not 30")
    }

    @Test("Frame-rate boost to 60 fps", .enabled(if: caps.frameInterpolation))
    func boost() async throws {
        let r = try await run(try await small()) { $0.enhance.frameRateBoost = 60 }
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 1) < 0.06)
        #expect(try await o.frameCount() >= 57)
    }

    @Test("AI noise reduction keeps every frame", .enabled(if: caps.temporalNoiseFilter))
    func denoise() async throws {
        let r = try await run(try await small()) { $0.filters.denoise = .medium }
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(try await o.frameCount() - 30) <= 1)
        let log = try String(contentsOf: r.logURL!, encoding: .utf8)
        #expect(log.contains("fastPath=false"))
    }

    @Test("Voice isolation keeps the audio length", .enabled(if: caps.voiceIsolation))
    func voice() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await run(f.h264_1080) { $0.audio.isolateVoice = true }
        let asset = AVURLAsset(url: r.outputURL)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        #expect(abs(try await audio.load(.timeRange).duration.seconds - 2) < 0.05)
    }
}

@Suite("New outputs through the job runner", .serialized)
struct OutputJobTests {
    @Test("MKV (HEVC) preset writes a Matroska file Transcode can read back")
    func mkv() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.h264_1080, "mkv-hevc")
        #expect(r.outputURL.pathExtension == "mkv")
        #expect(MatroskaDemuxer.sniff(r.outputURL))
        let info = try await MediaAnalyzer.analyze(r.outputURL)
        #expect(info.primaryVideo?.codec == .hevc)
        #expect(info.audio.count == 1)
        #expect(abs(info.duration - 2) < 0.1)
    }

    @Test("FLAC and Opus presets write real .flac / .opus files", arguments: ["caf-flac", "caf-opus"])
    func audioFiles(preset: String) async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.metadataTitle = "Tagged"
        let r = try await TestEnv.run(f.aac, preset, overrides: o)
        #expect(r.outputURL.pathExtension == (preset == "caf-flac" ? "flac" : "opus"))
        let info = try await MediaAnalyzer.analyze(r.outputURL)
        #expect(info.kind == .audio)
        #expect(abs(info.duration - 2) < 0.05)
    }

    @Test("Split by duration makes playable parts named Part 1, Part 2", arguments: ["smart-hevc", "mkv-hevc"])
    func split(preset presetID: String) async throws {
        let f = try await FixtureCache.shared.get()
        var preset = TestEnv.preset(presetID)
        preset.settings.split.mode = .duration
        preset.settings.split.minutes = 1.0 / 60 // one second
        preset.settings.video.keyframeInterval = 0.5 // so there's a keyframe to cut at
        let r = try await TestEnv.run([f.h264_1080], preset: preset, name: "split-\(presetID)")
        let folder = r.outputURL.deletingLastPathComponent()
        let parts = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("(Part ") }.sorted()
        #expect(parts.count == 2, "\(parts)")
        #expect(r.outputURL.lastPathComponent.contains("(Part 1)"))
        var total = 0.0
        for p in parts { total += try await MediaAnalyzer.analyze(folder.appendingPathComponent(p)).duration }
        #expect(abs(total - 2) < 0.15)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".") || $0 == ".DS_Store" })
    }

    @Test("Contact sheet preset writes one image")
    func contactSheet() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.h264_1080, "contact-sheet")
        #expect(r.outputURL.pathExtension == "jpg")
        let src = try #require(CGImageSourceCreateWithURL(r.outputURL as CFURL, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        #expect(props?[kCGImagePropertyPixelWidth] as? Int == 1600)
    }

    @Test("Merging into an audiobook gives one chapter per file")
    func audiobook() async throws {
        let f = try await FixtureCache.shared.get()
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("Chapter Two.m4a")
        try? FileManager.default.removeItem(at: second)
        try FileManager.default.copyItem(at: f.aac, to: second)
        let r = try await TestEnv.run([f.aac, second], preset: TestEnv.preset("audiobook"))
        #expect(r.outputURL.pathExtension == "m4b")
        let o = try await OutputProbe(r.outputURL)
        #expect(o.chapters == 2)
        #expect(abs(o.duration - 4) < 0.1)
    }
}
