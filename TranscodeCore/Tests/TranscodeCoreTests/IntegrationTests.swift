import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import TranscodeCore
import TranscodeFixtures

@Suite("Pipeline integration", .serialized)
struct IntegrationTests {
    @Test("H.264 → Smart HEVC takes the zero-copy fast path on the hardware encoder")
    func smartHEVCFastPath() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.h264_1080, "smart-hevc")
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 2) <= 1.0 / 30 + 0.01)
        #expect(o.dimensions?.width == 1920 && o.dimensions?.height == 1080)
        #expect(o.codec == kCMVideoCodecType_HEVC)
        #expect(o.audio.count == 1)
        if TestEnv.hasHardwareHEVC { #expect(r.usedHardwareEncoder == true) }
        #expect(r.outputURL.lastPathComponent == "h264-1080p (Transcode).mp4")
        let log = try String(contentsOf: r.logURL!, encoding: .utf8)
        #expect(log.contains("fastPath=true"))
    }

    @Test("HLG HDR survives Smart HEVC (10-bit, HLG transfer)")
    func hdrPreserved() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.hevcHLG, "smart-hevc")
        let o = try await OutputProbe(r.outputURL)
        #expect(o.extensionValue(kCMFormatDescriptionExtension_TransferFunction) == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String))
        #expect(o.extensionValue(kCMFormatDescriptionExtension_ColorPrimaries) == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String))
        let info = try await MediaAnalyzer.analyze(r.outputURL)
        #expect(info.primaryVideo?.bitDepth == 10)
        // Apple's HEVC encoder adds Dolby Vision 8.4 (HLG-compatible) configuration to HLG output.
        #expect([.hlg, .dolbyVision].contains(info.primaryVideo?.hdr))
    }

    @Test("HDR → H.264 is tone-mapped to SDR BT.709")
    func hdrToneMapped() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.hevcHLG, "smart-h264")
        let o = try await OutputProbe(r.outputURL)
        #expect(o.codec == kCMVideoCodecType_H264)
        #expect(o.extensionValue(kCMFormatDescriptionExtension_TransferFunction) == (kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String))
    }

    @Test("Rotation metadata is preserved on the fast path and baked when processing")
    func rotation() async throws {
        let f = try await FixtureCache.shared.get()
        let fast = try await TestEnv.run(f.rotated, "smart-hevc")
        let o1 = try await OutputProbe(fast.outputURL)
        let t1 = try await o1.transform()
        #expect(MediaAnalyzer.rotationOf(t1).0 == 90)
        #expect(o1.dimensions?.width == 1280)

        var overrides = JobOverrides()
        overrides.resolution = .fit(640, 640)
        let scaled = try await TestEnv.run(f.rotated, "smart-hevc", overrides: overrides)
        let o2 = try await OutputProbe(scaled.outputURL)
        let t2 = try await o2.transform()
        #expect(t2.isIdentity)
        #expect(o2.dimensions?.width == 360 && o2.dimensions?.height == 640)
    }

    @Test("Two audio tracks, chapters and a tx3g subtitle track are carried over")
    func richPassThrough() async throws {
        let f = try await FixtureCache.shared.get()
        let src = try await OutputProbe(f.rich)
        #expect(src.chapters == 3, "fixture should have chapters")
        let r = try await TestEnv.run(f.rich, "smart-hevc")
        let o = try await OutputProbe(r.outputURL)
        #expect(o.audio.count == 2)
        #expect(o.chapters == 3)
        #expect(o.subtitles.count >= 1)
        let langs = try await o.audio.asyncMap { try await $0.load(.languageCode) }
        #expect(Set(langs.compactMap { $0 }) == ["eng", "fra"])
    }

    @Test("Target size: under 1 MB lands under 1 MB")
    func targetSizeUnder1MB() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.targetSize = TargetSize(bytes: 1_000_000)
        let r = try await TestEnv.run(f.h264_1080, "smart-hevc", overrides: o)
        #expect(r.outputBytes <= 1_000_000)
        #expect(r.outputBytes > 300_000, "should use a good part of the budget")
        #expect(r.summary.contains("under your 1 MB target"))
    }

    @Test("Remux stream-copies video samples byte-for-byte")
    func remuxByteIdentical() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.h264_1080, "remux-mov")
        #expect(r.outputURL.pathExtension == "mov")
        let a = try await sampleData(f.h264_1080)
        let b = try await sampleData(r.outputURL)
        #expect(a.count == b.count && a == b)
    }

    @Test("Trim to 0.5–1.5 s gives a 1 s file")
    func trim() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.trimStart = 0.5
        o.trimEnd = 1.5
        let r = try await TestEnv.run(f.h264_1080, "smart-h264", overrides: o)
        let p = try await OutputProbe(r.outputURL)
        #expect(abs(p.duration - 1.0) < 0.08)
    }

    @Test("Variable frame rate timing is preserved")
    func vfrPreserved() async throws {
        let f = try await FixtureCache.shared.get()
        let src = try await OutputProbe(f.vfr).frameCount()
        let r = try await TestEnv.run(f.vfr, "smart-hevc")
        let out = try await OutputProbe(r.outputURL).frameCount()
        #expect(src == out)
    }

    @Test("Peak frame rate cap halves a 30 fps clip to 15 fps")
    func frameRateCap() async throws {
        let f = try await FixtureCache.shared.get()
        var o = JobOverrides()
        o.frameRate = .peak(15)
        let r = try await TestEnv.run(f.h264_1080, "smart-hevc", overrides: o)
        let n = try await OutputProbe(r.outputURL).frameCount()
        #expect((29...31).contains(n))
    }

    @Test("Audio: AAC → ALAC, WAV and AIFF")
    func audioConversions() async throws {
        let f = try await FixtureCache.shared.get()
        for id in ["alac", "wav-16", "aiff", "aac-128"] {
            let r = try await TestEnv.run(f.aac, id, name: "audio-\(id)")
            let p = try await OutputProbe(r.outputURL)
            #expect(p.audio.count == 1, "\(id)")
            #expect(abs(p.duration - 2) < 0.1, "\(id)")
        }
    }

    @Test("Extract audio from a video")
    func extractAudio() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.h264_1080, "audio-aac-256")
        let p = try await OutputProbe(r.outputURL)
        #expect(r.outputURL.pathExtension == "m4a")
        #expect(p.video == nil && p.audio.count == 1)
    }

    @Test("Images: JPEG → HEIC/PNG, and a size target")
    func images() async throws {
        let f = try await FixtureCache.shared.get()
        let heic = try await TestEnv.run(f.jpeg, "heic")
        #expect(heic.outputURL.pathExtension == "heic")
        let png = try await TestEnv.run(f.heic, "png")
        let info = try await MediaAnalyzer.analyze(png.outputURL)
        #expect(info.image?.width == 1600)
        var o = JobOverrides()
        o.targetSize = TargetSize(bytes: 60_000)
        let small = try await TestEnv.run(f.png, "jpeg", overrides: o)
        #expect(small.outputBytes <= 60_000)
    }

    @Test("Images → PDF")
    func pdf() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run([f.jpeg, f.png, f.heic], preset: TestEnv.preset("pdf"))
        let doc = CGPDFDocument(r.outputURL as CFURL)
        #expect(doc?.numberOfPages == 3)
    }

    @Test("Windows Media is refused with a specific message")
    func unsupported() async throws {
        let f = try await FixtureCache.shared.get()
        let info = try await MediaAnalyzer.analyze(f.wmv)
        #expect(info.kind == .unsupported)
        #expect(info.unsupportedReason?.message.contains("Windows Media") == true)
        await #expect(throws: TranscodeError.self) { try await TestEnv.run(f.wmv, "smart-hevc") }
    }

    @Test("ProRes 422 output")
    func prores() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.prores, "prores-422")
        let p = try await OutputProbe(r.outputURL)
        #expect(p.codec == kCMVideoCodecType_AppleProRes422)
    }

    @Test("Animated GIF from video")
    func gif() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run(f.h264_1080, "gif")
        let src = CGImageSourceCreateWithURL(r.outputURL as CFURL, nil)!
        #expect(CGImageSourceGetCount(src) >= 20)
    }

    @Test("Merge two clips into one")
    func merge() async throws {
        let f = try await FixtureCache.shared.get()
        let r = try await TestEnv.run([f.h264_1080, f.vfr], preset: TestEnv.preset("smart-h264"))
        let p = try await OutputProbe(r.outputURL)
        #expect(abs(p.duration - 4) < 0.15)
        #expect(p.dimensions?.width == 1920)
    }

    @Test("Sidecar .srt: soft-embedded, and burned in")
    func sidecarSubtitles() async throws {
        let f = try await FixtureCache.shared.get()
        let soft = try await TestEnv.run(f.h264_1080, "smart-hevc", sidecars: [f.srt])
        let p = try await OutputProbe(soft.outputURL)
        #expect(p.subtitles.count == 1)
        var o = JobOverrides()
        o.subtitleMode = .burnIn
        let burned = try await TestEnv.run(f.h264_1080, "smart-hevc", overrides: o, sidecars: [f.srt])
        let log = try String(contentsOf: burned.logURL!, encoding: .utf8)
        #expect(log.contains("burn-in"))
        #expect(log.contains("fastPath=false"))
    }

    @Test("Cancelling leaves no partial or output file")
    func cancel() async throws {
        let f = try await FixtureCache.shared.get()
        let folder = TestEnv.outputFolder()
        let control = JobControl()
        Task {
            try? await Task.sleep(nanoseconds: 60_000_000)
            control.cancel()
        }
        var o = JobOverrides()
        o.filters = FilterSettings()
        o.filters?.denoise = .strong
        await #expect(throws: TranscodeError.cancelled) {
            try await TestEnv.run([f.h264_1080], preset: TestEnv.preset("smart-hevc"), overrides: o, folder: folder, control: control)
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0 != "logs" }
        #expect(leftovers.isEmpty, "\(leftovers)")
    }

    @Test("Never overwrites: second run gets (2)")
    func noOverwrite() async throws {
        let f = try await FixtureCache.shared.get()
        let folder = TestEnv.outputFolder()
        let a = try await TestEnv.run([f.aac], preset: TestEnv.preset("aac-128"), folder: folder)
        let b = try await TestEnv.run([f.aac], preset: TestEnv.preset("aac-128"), folder: folder)
        #expect(a.outputURL != b.outputURL)
        #expect(b.outputURL.lastPathComponent == "audio (Transcode) (2).m4a")
    }

    private func sampleData(_ url: URL) async throws -> [Data] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out)
        reader.startReading()
        var result: [Data] = []
        while let s = out.copyNextSampleBuffer(), let b = CMSampleBufferGetDataBuffer(s) {
            let len = CMBlockBufferGetDataLength(b)
            var d = Data(count: len)
            d.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
            result.append(d)
        }
        return result
    }
}

extension Sequence {
    func asyncMap<T>(_ f: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await f(e)) }
        return out
    }
}
