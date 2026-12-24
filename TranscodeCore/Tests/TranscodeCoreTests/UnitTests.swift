import Foundation
import Testing
@testable import TranscodeCore

@Suite("Size targeting solver")
struct SizeTargetingTests {
    static let durations: [Double] = [5, 30, 60, 180, 600, 1800, 3600]
    static let targets: [Double] = [8, 10, 16, 25, 50, 60, 100, 500]
    static let sources: [(Int, Int, Double)] = [(3840, 2160, 60), (1920, 1080, 30), (1080, 1920, 30), (1280, 720, 24), (640, 360, 25)]

    @Test("Predicted size never exceeds the target across the matrix")
    func predictedUnderTarget() throws {
        for d in Self.durations {
            for mb in Self.targets {
                for (w, h, fps) in Self.sources {
                    let input = SizeTargeting.Input(targetBytes: Int64(mb * 1_000_000), duration: d, sourceWidth: w,
                                                    sourceHeight: h, sourceFPS: fps)
                    guard let plan = try? SizeTargeting.plan(input) else { continue }
                    #expect(plan.predictedBytes <= input.targetBytes, "d=\(d) mb=\(mb) \(w)x\(h)")
                    #expect(plan.width % 2 == 0 && plan.height % 2 == 0)
                    #expect(plan.width <= max(w, h) && plan.height <= max(w, h))
                    #expect((plan.height > plan.width) == (h > w) || plan.width == plan.height)
                }
            }
        }
    }

    @Test("Short clips keep full resolution; long clips step down the ladder")
    func ladder() throws {
        let short = try SizeTargeting.plan(.init(targetBytes: 25_000_000, duration: 10, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30))
        #expect(short.height == 1080)
        #expect(!short.isRough)
        let long = try SizeTargeting.plan(.init(targetBytes: 25_000_000, duration: 600, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 60))
        #expect(long.height < 1080)
        #expect(long.bitsPerPixel >= SizeTargeting.bppFloor(.hevc) || long.isRough)
    }

    @Test("Hopeless targets are flagged rough, impossible ones throw")
    func edgeCases() throws {
        let rough = try SizeTargeting.plan(.init(targetBytes: 100_000_000, duration: 3600, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30))
        #expect(rough.isRough)
        #expect(rough.height == 360)
        #expect(throws: TranscodeError.self) {
            try SizeTargeting.plan(.init(targetBytes: 1_000_000, duration: 3600, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30))
        }
    }

    @Test("A generous target never inflates a small file")
    func ceiling() throws {
        var input = SizeTargeting.Input(targetBytes: 25_000_000, duration: 2, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30)
        let noSource = try SizeTargeting.plan(input)
        #expect(noSource.isCapped)
        #expect(Double(noSource.videoKbps) <= SizeTargeting.bppCeiling(.hevc) * 1920 * 1080 * 30 / 1000 + 1)
        input.sourceVideoKbps = 3_000
        let fromSource = try SizeTargeting.plan(input)
        #expect(fromSource.videoKbps <= 3_150)
        #expect(fromSource.summary.hasSuffix("already smaller than the limit, full quality kept"))
    }

    @Test("Quality tiers are ordered and map to quality values")
    func tiers() {
        let qs = QualityTier.allCases.compactMap(\.quality)
        #expect(qs == qs.sorted(by: >))
        #expect(QualityTier.preset.quality == nil)
    }

    @Test("H.264 fallback when HEVC is unavailable")
    func h264Fallback() throws {
        let p = try SizeTargeting.plan(.init(targetBytes: 25_000_000, duration: 60, sourceWidth: 1920, sourceHeight: 1080,
                                             sourceFPS: 30, hevcAvailable: false))
        #expect(p.codec == .h264)
    }

    @Test("Corrective pass scales the bitrate down when over")
    func corrective() {
        #expect(SizeTargeting.correctedKbps(current: 1000, target: 25_000_000, actual: 27_000_000) < 1000)
        #expect(SizeTargeting.correctedKbps(current: 1000, target: 25_000_000, actual: 18_000_000) > 1000)
    }

    @Test("Audio-only target solves bitrate directly")
    func audioOnly() throws {
        let (kbps, codec) = try SizeTargeting.audioKbps(targetBytes: 10_000_000, duration: 600)
        #expect(codec == .aac || codec == .heAAC)
        #expect(Double(kbps) * 1000 / 8 * 600 <= 10_000_000)
    }

    @Test("Plan summary reads like the spec")
    func summary() throws {
        let p = try SizeTargeting.plan(.init(targetBytes: 25_000_000, duration: 60, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30))
        #expect(p.summary.hasPrefix("1080p · 30 fps · HEVC · ~"))
    }
}

@Suite("Presets")
struct PresetTests {
    @Test("Built-in presets round-trip through JSON unchanged")
    func roundTrip() throws {
        let file = PresetFile(presets: BuiltInPresets.all)
        let decoded = try PresetFile.decode(try file.encoded())
        #expect(decoded.presets == BuiltInPresets.all)
    }

    @Test("Every preset has an id, name, icon and a one-sentence summary; ids are unique")
    func metadata() {
        let ids = BuiltInPresets.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        for p in BuiltInPresets.all {
            #expect(!p.name.isEmpty && !p.icon.isEmpty && p.summary.hasSuffix("."), "\(p.id)")
        }
        #expect(BuiltInPresets.all.contains { $0.id == BuiltInPresets.defaultPresetID })
    }

    @Test("Partial JSON decodes with defaults (forward compatible)")
    func lenient() throws {
        let json = #"{"formatVersion":1,"presets":[{"id":"x","name":"X","settings":{"video":{"codec":"h264"}}}]}"#
        let f = try PresetFile.decode(Data(json.utf8))
        #expect(f.presets[0].settings.video.codec == .h264)
        #expect(f.presets[0].settings.audio.codec == .aac)
        #expect(f.presets[0].group == .myPresets)
        #expect(f.presets[0].isBuiltIn == false)
    }

    @Test("Duplicating a preset makes an editable user copy")
    func duplicate() {
        let p = BuiltInPresets.all[0].duplicatedForEditing()
        #expect(p.group == .myPresets && !p.isBuiltIn && p.id.hasPrefix("user."))
    }

    @Test("Capability filtering hides presets this Mac can't run")
    func capabilityFiltering() {
        var caps = TestEnv.caps
        caps.encoders[.av1] = nil
        let av1 = BuiltInPresets.all.first { $0.id == "av1" }!
        #expect(!caps.supports(av1))
        caps.imageWriteTypes.removeAll { $0 == "org.webmproject.webp" }
        #expect(!caps.supports(BuiltInPresets.all.first { $0.id == "webp" }!))
        #expect(caps.supports(BuiltInPresets.all.first { $0.id == "smart-hevc" }!))
    }
}

@Suite("Naming and output")
struct NamingTests {
    @Test("Template tokens")
    func tokens() {
        let v = NamingTemplate.Values(name: "Holiday", preset: "Smart HEVC", width: 1920, height: 1080, codec: "HEVC",
                                      date: Date(timeIntervalSince1970: 0))
        #expect(NamingTemplate.render("{name} (Transcode)", v) == "Holiday (Transcode)")
        #expect(NamingTemplate.render("{name} {width}x{height}", v) == "Holiday 1920x1080")
        #expect(NamingTemplate.render("{name} - {preset}", v) == "Holiday - Smart HEVC")
        #expect(NamingTemplate.render("{date} {name}", v).hasSuffix(" Holiday"))
        let noSize = NamingTemplate.Values(name: "Max Payne", preset: "P")
        #expect(NamingTemplate.render("{name} {width}x{height}", noSize) == "Max Payne")
        #expect(NamingTemplate.render("a/b:c", noSize) == "a-b-c")
    }

    @Test("Unique URLs never collide with existing files or the source")
    func unique() throws {
        let dir = TestEnv.outputFolder()
        let first = NamingTemplate.uniqueURL(folder: dir, base: "clip", ext: "mp4")
        FileManager.default.createFile(atPath: first.path, contents: Data())
        let second = NamingTemplate.uniqueURL(folder: dir, base: "clip", ext: "mp4")
        #expect(second.lastPathComponent == "clip (2).mp4")
        let src = dir.appendingPathComponent("movie.mp4")
        let avoid = NamingTemplate.uniqueURL(folder: dir, base: "movie", ext: "mp4", avoid: src)
        #expect(avoid != src)
    }

    @Test("Partial files are hidden and cleaned")
    func partial() {
        let dir = TestEnv.outputFolder()
        let final = dir.appendingPathComponent("a.mp4")
        let partial = AtomicOutput.partialURL(for: final)
        #expect(partial.lastPathComponent.hasPrefix(".") && partial.pathExtension == "transcode-partial")
        FileManager.default.createFile(atPath: partial.path, contents: Data([1]))
        AtomicOutput.cleanStalePartials(in: dir)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test("Folder collection skips hidden files and respects depth")
    func collect() throws {
        let dir = TestEnv.outputFolder()
        let deep = dir.appendingPathComponent("a/b/c/d/e/f", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("one.mov").path, contents: Data())
        FileManager.default.createFile(atPath: dir.appendingPathComponent(".hidden.mov").path, contents: Data())
        FileManager.default.createFile(atPath: dir.appendingPathComponent("a/two.m4a").path, contents: Data())
        FileManager.default.createFile(atPath: deep.appendingPathComponent("too-deep.mov").path, contents: Data())
        FileManager.default.createFile(atPath: dir.appendingPathComponent("notes.txt").path, contents: Data())
        let found = FileCollector.collect([dir], maxDepth: 3).map(\.lastPathComponent)
        #expect(Set(found) == ["one.mov", "two.m4a"])
    }
}

@Suite("Capability probe")
struct CapabilityTests {
    @Test("Probe finds Apple silicon encoders and ImageIO types")
    func probe() {
        let caps = TestEnv.caps
        #expect(caps.encoders[.h264] != nil)
        #expect(caps.encoders[.hevc] != nil)
        #expect(caps.imageWriteTypes.contains("public.jpeg"))
        #expect(caps.canWriteAudio(.aac, in: .m4a))
        #expect(caps.canWriteAudio(.alac, in: .m4a))
        #expect(!caps.canWriteAudio(.aac, in: .wav))
        #expect(caps.hardwareDecode["VP9"] != nil)
        #expect(caps.mediaEngineCount >= 1)
    }

    @Test("Media Engine estimate from chip names")
    func engines() {
        #expect(HardwareProbe.estimateMediaEngines(chip: "Apple M1") == 1)
        #expect(HardwareProbe.estimateMediaEngines(chip: "Apple M2 Max") == 2)
        #expect(HardwareProbe.estimateMediaEngines(chip: "Apple M3 Ultra") == 4)
    }

    @Test("Capabilities cache round-trips")
    func cache() {
        let url = TestEnv.outputFolder().appendingPathComponent("caps.json")
        CapabilityCache.save(TestEnv.caps, to: url)
        #expect(CapabilityCache.load(from: url) == TestEnv.caps)
    }
}

@Suite("Subtitle parsing")
struct SubtitleTests {
    @Test("SRT and WebVTT")
    func parse() {
        let srt = "1\n00:00:01,000 --> 00:00:02,500\n<i>Hello</i>\nworld\n\n2\n00:01:00,000 --> 00:01:01,000\nBye\n"
        let cues = SubtitleParser.parse(srt)
        #expect(cues.count == 2)
        #expect(cues[0].text == "Hello\nworld")
        #expect(cues[1].start == 60)
        let vtt = "WEBVTT\n\nintro\n00:00.500 --> 00:02.000 align:center\nHi\n"
        let v = SubtitleParser.parse(vtt)
        #expect(v.count == 1 && v[0].start == 0.5 && v[0].end == 2)
    }
}

@Suite("Settings resolver")
struct ResolverTests {
    func info(width: Int = 1920, height: Int = 1080, hdr: HDRFormat = .sdr, bitDepth: Int = 8, rotation: Int = 0) -> MediaInfo {
        var i = MediaInfo.placeholder(url: URL(fileURLWithPath: "/tmp/x.mov"), kind: .video)
        i.duration = 60
        i.video = [VideoTrackInfo(trackID: 1, codecFourCC: "avc1", codec: .h264, encodedWidth: width, encodedHeight: height,
                                  displayWidth: rotation % 180 == 0 ? width : height, displayHeight: rotation % 180 == 0 ? height : width,
                                  rotation: rotation, isMirrored: false, transform: [1, 0, 0, 1, 0, 0], nominalFrameRate: 30,
                                  minFrameDuration: 1 / 30, isVariableFrameRate: false, estimatedBitrate: 10_000_000,
                                  bitDepth: bitDepth, hdr: hdr, colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil,
                                  pixelAspectRatio: 1, isInterlaced: false, hasAlpha: false, isSpatial: false)]
        i.audio = [AudioTrackInfo(trackID: 2, formatFourCC: "aac", codecName: "AAC", channels: 6, sampleRate: 48_000,
                                  estimatedBitrate: 384_000, languageCode: "en", isEnabled: true)]
        return i
    }

    @Test("Smart HEVC picks 10-bit for HDR sources and 8-bit otherwise")
    func smartBitDepth() throws {
        let p = TestEnv.preset("smart-hevc")
        let sdr = try SettingsResolver.resolve(settings: p.settings, info: info(), capabilities: TestEnv.caps)
        #expect(sdr.video?.tenBit == false)
        #expect(sdr.video?.isFastPath == true)
        let hdr = try SettingsResolver.resolve(settings: p.settings, info: info(hdr: .hlg, bitDepth: 10), capabilities: TestEnv.caps)
        #expect(hdr.video?.tenBit == true)
        #expect(hdr.video?.toneMap == false)
    }

    @Test("Fit boxes follow the source orientation")
    func geometry() {
        let (w, h, _, _) = SettingsResolver.outputGeometry(rule: .fit(1920, 1080), srcW: 2160, srcH: 3840)
        #expect(w == 1080 && h == 1920)
        let (w2, h2, pw, ph) = SettingsResolver.outputGeometry(rule: .exact(1080, 1920, fill: .letterbox), srcW: 1920, srcH: 1080)
        #expect(w2 == 1080 && h2 == 1920 && pw == 1080 && ph == 608)
        let (_, _, cw, ch) = SettingsResolver.outputGeometry(rule: .exact(1080, 1920, fill: .crop), srcW: 1920, srcH: 1080)
        #expect(ch == 1920 && cw > 1080)
    }

    @Test("5.1 AAC stays 5.1 unless a mixdown is chosen; stereo mixdown honoured")
    func audio() throws {
        var s = TestEnv.preset("smart-hevc").settings
        s.audio.passthroughWhenCompatible = false
        let p = try SettingsResolver.resolve(settings: s, info: info(), capabilities: TestEnv.caps)
        #expect(p.audio.first?.channels == 6)
        s.audio.mixdown = .stereo
        let q = try SettingsResolver.resolve(settings: s, info: info(), capabilities: TestEnv.caps)
        #expect(q.audio.first?.channels == 2)
    }

    @Test("Target size overrides rate control and picks ABR")
    func target() throws {
        let p = try SettingsResolver.resolve(settings: TestEnv.preset("under-25").settings, info: info(), capabilities: TestEnv.caps)
        #expect(p.video?.rate.mode == .averageBitrate)
        #expect(p.targetPlan != nil)
        #expect((p.targetPlan?.predictedBytes ?? .max) <= 25_000_000)
    }
}
