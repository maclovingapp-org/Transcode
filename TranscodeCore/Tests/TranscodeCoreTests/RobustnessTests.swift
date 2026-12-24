import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import TranscodeCore
import TranscodeFixtures
import UniformTypeIdentifiers

/// Damaged and hostile files, jobs that run at the same time, and what cancelled jobs leave behind.
@Suite("Robustness", .serialized)
struct RobustnessTests {
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static func folder(_ name: String = #function) throws -> URL {
        let url = TestEnv.outputFolder("robust" + name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Reads a whole file the way the remuxer does. A crash here takes the test run down.
    @discardableResult
    func drain(_ url: URL) -> Int {
        guard let d = try? ForeignMedia.makeDemuxer(url) else { return 0 }
        var first: [Int: Data] = [:]
        var packets = 0
        while packets < 20_000, let p = try? d.nextPacket() {
            packets += 1
            if first[p.track] == nil { first[p.track] = p.frames.first }
        }
        for t in d.tracks {
            _ = ForeignCodecs.video(t, firstFrame: first[t.number])
            _ = ForeignCodecs.audio(t)
        }
        return packets
    }

    // MARK: - Hostile containers

    static func matroska(info: [Data] = [EBMLWriter.uint(0x2A_D7B1, 1_000_000)], track: [Data], cluster: [Data]) -> Data {
        let E = EBMLWriter.self
        return E.master(0x1A45_DFA3, [E.string(0x4282, "matroska")])
            + E.master(0x1853_8067, [E.master(0x1549_A966, info), E.master(0x1654_AE6B, [E.master(0xAE, track)]), E.master(0x1F43_B675, cluster)])
    }

    @Test("Matroska numbers at the edge of 64 bits are refused, not trapped on", arguments: [
        UInt64.max, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64(UInt32.max) + 1,
    ])
    func hugeNumbers(_ n: UInt64) throws {
        let E = EBMLWriter.self
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let block = E.element(0xA3, Data([0x81, 0x7F, 0xFF, 0x80]) + Data(count: 32))
        let video = E.master(0xE0, [0xB0, 0xBA, 0x54B0, 0x54BA, 0x54AA, 0x54BB, 0x54CC, 0x54DD].map { E.uint($0, n) }
            + [E.master(0x55B0, [0x55B1, 0x55B2, 0x55B9, 0x55BA, 0x55BB, 0x55BC, 0x55BD].map { E.uint($0, n) })])
        let audio = E.master(0xE1, [E.uint(0x9F, n), E.uint(0x6264, n), E.float(0xB5, .infinity)])
        let files = [
            Self.matroska(track: [E.uint(0xD7, 1), E.uint(0x83, 1), E.string(0x86, "V_VP9"), E.uint(0x23_E383, n), E.uint(0x56AA, n), video],
                          cluster: [E.uint(0xE7, n), block]),
            Self.matroska(info: [E.uint(0x2A_D7B1, n), E.float(0x4489, .infinity)], track: [E.uint(0xD7, 1), E.uint(0x83, 2), E.string(0x86, "A_PCM/INT/LIT"), audio],
                          cluster: [E.uint(0xE7, 1000), block, E.master(0xA0, [E.element(0xA1, Data([0x81, 0, 0, 0]) + Data(count: 8)), E.uint(0x9B, n)])]),
            Self.matroska(track: [E.uint(0xD7, n), E.uint(0x83, 2), E.string(0x86, "A_AAC")], cluster: [block]),
        ]
        for (i, data) in files.enumerated() {
            let url = dir.appendingPathComponent("\(i).mkv")
            try data.write(to: url)
            drain(url)
        }
    }

    @Test("Laced blocks with impossible sizes are skipped")
    func badLacing() throws {
        let E = EBMLWriter.self
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 256 EBML-laced frames that each claim 2^56 - 2 bytes, then a normal block.
        let huge = Data([0x81, 0, 0, 0x86, 0xFF, 0x01] + [UInt8](repeating: 0xFF, count: 6) + [0xFE]) + Data(repeating: 0xBF, count: 300)
        let good = Data([0x81, 0, 1, 0x80]) + Data([1, 2, 3])
        let url = dir.appendingPathComponent("lacing.mkv")
        try Self.matroska(track: [E.uint(0xD7, 1), E.uint(0x83, 2), E.string(0x86, "A_AAC")],
                          cluster: [E.uint(0xE7, 0), E.element(0xA3, huge), E.element(0xA3, good)]).write(to: url)
        let d = try MatroskaDemuxer(url: url)
        #expect(try d.nextPacket()?.frames == [Data([1, 2, 3])])
    }

    @Test("A small compressed block can't unpack into gigabytes")
    func decompressionBomb() throws {
        let zeros = Data(count: 200 << 20)
        let bomb = Data([0x78, 0x9C]) + ((try (zeros as NSData).compressed(using: .zlib)) as Data)
        #expect(bomb.count < 2 << 20)
        #expect(MatroskaDemuxer.inflate(bomb) == nil)
        let normal = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        #expect(MatroskaDemuxer.inflate(Data([0x78, 0x9C]) + ((try (normal as NSData).compressed(using: .zlib)) as Data)) == normal)
    }

    @Test("Ogg streams with a zero sample rate or an absurd position don't crash")
    func badOgg() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        func page(_ packets: [Data], granule: Int64, sequence: UInt32, bos: Bool = false) -> Data {
            var d = Data("OggS".utf8) + Data([0, bos ? 2 : 0])
            withUnsafeBytes(of: granule.littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(7).littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: sequence.littleEndian) { d.append(contentsOf: $0) }
            d.append(contentsOf: [0, 0, 0, 0, UInt8(packets.count)] + packets.map { UInt8($0.count) })
            packets.forEach { d.append($0) }
            return d
        }
        let vorbis = Data([1]) + Data("vorbis".utf8) + Data(count: 23) // sample rate 0
        let opus = Data("OpusHead".utf8) + Data([1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0])
        let files = [
            page([vorbis], granule: 0, sequence: 0, bos: true) + page([Data([3, 1]), Data([5, 1])], granule: 0, sequence: 1)
                + page([Data([0, 1, 2])], granule: 960, sequence: 2),
            page([opus], granule: 0, sequence: 0, bos: true) + page([Data("OpusTags".utf8) + Data(count: 8)], granule: 0, sequence: 1)
                + page([Data([0xFC, 1, 2])], granule: .max, sequence: 2) + page([Data([0xFC, 1, 2])], granule: .max - 1, sequence: 3),
        ]
        for (i, data) in files.enumerated() {
            let url = dir.appendingPathComponent("\(i).ogg")
            try data.write(to: url)
            drain(url)
        }
    }

    @Test("FLV metadata can hold any number", arguments: [Double.nan, .infinity, -1, 1e300, 1e-300])
    func badFLV(_ value: Double) throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        var meta = Data([2, 0, 10]) + Data("onMetaData".utf8) + Data([8, 0, 0, 0, 4])
        for key in ["width", "height", "framerate", "duration"] {
            meta += Data([0, UInt8(key.utf8.count)]) + Data(key.utf8) + Data([0])
            withUnsafeBytes(of: value.bitPattern.bigEndian) { meta.append(contentsOf: $0) }
        }
        meta += Data([0, 0, 9])
        func tag(_ type: UInt8, _ body: Data) -> Data {
            Data([type, UInt8(body.count >> 16), UInt8(body.count >> 8 & 0xFF), UInt8(body.count & 0xFF), 0, 0, 0, 0, 0, 0, 0]) + body + Data(count: 4)
        }
        let url = dir.appendingPathComponent("a.flv")
        try (Data("FLV".utf8) + Data([1, 5, 0, 0, 0, 9, 0, 0, 0, 0]) + tag(18, meta) + tag(9, Data([0x17, 0, 0, 0, 0, 1, 2, 3])) + tag(8, Data([0xAF, 0, 0x11, 0x90]))).write(to: url)
        let d = try FLVDemuxer(url: url)
        #expect(d.tracks.allSatisfy { $0.width >= 0 && $0.width <= 65536 })
        #expect(d.duration.map(\.isFinite) ?? true)
        drain(url)
    }

    @Test("Randomly damaged MKV, Ogg and FLV files never crash the readers")
    func fuzz() async throws {
        let f = try await FixtureCache.shared.get()
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mkv = dir.appendingPathComponent("a.mkv"), laced = dir.appendingPathComponent("b.mkv")
        let ogg = dir.appendingPathComponent("a.ogg"), flac = dir.appendingPathComponent("b.ogg"), flv = dir.appendingPathComponent("a.flv")
        var o = MatroskaFixture.Options()
        o.chapters = [("One", 0), ("Two", 1)]
        o.subtitles = [(0.2, 0.9, "Hi")]
        try await MatroskaFixture.make(from: f.vfr, to: mkv, options: o)
        o.lacing = .ebml
        o.opus = true
        try await MatroskaFixture.make(from: f.vfr, to: laced, options: o)
        try await OggFixture.make(.opus, from: f.aac, to: ogg)
        try await OggFixture.make(.flac, from: f.aac, to: flac)
        try await FLVFixture.make(from: f.vfr, to: flv)

        var g = Generator(state: 2026)
        let deadline = Date().addingTimeInterval(12)
        var rounds = 0
        for source in [mkv, laced, ogg, flac, flv] {
            let clean = try Data(contentsOf: source).prefix(300_000)
            #expect(drain(source) > 0)
            for i in 0..<120 where Date() < deadline {
                var d = Data(clean)
                // Half the rounds aim at the headers, where the structure is.
                let reach = i % 2 == 0 ? min(2000, d.count) : d.count
                for _ in 0..<Int.random(in: 1...24, using: &g) {
                    let at = Int.random(in: 4..<reach, using: &g)
                    let run = min(Int.random(in: 1...8, using: &g), d.count - at)
                    let byte: UInt8 = [0xFF, 0x00, 0x7F, 0x80, UInt8.random(in: 0...255, using: &g)].randomElement(using: &g)!
                    for k in at..<(at + run) { d[k] = byte }
                }
                if i % 5 == 0 { d = d.prefix(Int.random(in: 4..<d.count, using: &g)) }
                let url = dir.appendingPathComponent("fuzz." + source.pathExtension)
                try d.write(to: url)
                drain(url)
                if i % 12 == 0 {
                    let demuxer = try? ForeignMedia.makeDemuxer(url)
                    if let demuxer { _ = try? Remuxer(demuxer: demuxer, output: dir.appendingPathComponent("out.mov")).run(progress: { _ in }) { Date() > deadline } }
                }
                rounds += 1
            }
        }
        #expect(rounds > 50)
    }

    // MARK: - The cache of prepared copies

    @Test("Cleaning the cache spares copies in use, copies being written and the newest one")
    func prune() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        func add(_ key: String, age: TimeInterval, bytes: Int = 1000) throws {
            try Data(count: bytes).write(to: dir.appendingPathComponent("\(key).mov"))
            let json = dir.appendingPathComponent("\(key).json")
            try Data("{}".utf8).write(to: json)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: json.path)
        }
        let token = UUID().uuidString
        try add("\(token)new", age: 1, bytes: 5000) // bigger than the whole budget
        try add("\(token)leased", age: 100)
        try add("\(token)old", age: 200)
        try Data(count: 10).write(to: dir.appendingPathComponent("\(token)writing.partial.mov"))
        try Data(count: 10).write(to: dir.appendingPathComponent("\(token)stale.partial.mov"))
        PreparedFiles.shared.retain("\(token)leased")
        PreparedFiles.shared.retain("\(token)writing")
        defer {
            PreparedFiles.shared.release("\(token)leased")
            PreparedFiles.shared.release("\(token)writing")
        }
        ForeignMedia.pruneCache(in: dir, maxBytes: 2000, maxAge: 86400)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".mov") }.map { $0.replacingOccurrences(of: token, with: "") })
        #expect(left == ["new.mov", "leased.mov", "writing.partial.mov"])
    }

    @Test("Several MKVs added at once all open")
    func concurrentPrepare() async throws {
        let f = try await FixtureCache.shared.get()
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for i in 0..<6 {
            let url = dir.appendingPathComponent("\(i).mkv")
            try await MatroskaFixture.make(from: i % 2 == 0 ? f.vfr : f.h264_1080, to: url)
            urls.append(url)
        }
        try await withThrowingTaskGroup(of: MediaKind.self) { group in
            for url in urls { group.addTask { try await MediaAnalyzer.analyze(url).kind } }
            for try await kind in group { #expect(kind == .video) }
        }
    }

    @Test("Giving up on a file while it's prepared doesn't break the next request for it")
    func cancelPrepare() async throws {
        let f = try await FixtureCache.shared.get()
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.mkv")
        try await MatroskaFixture.make(from: f.h264_1080, to: url)
        for _ in 0..<5 {
            let t = Task { try await ForeignMedia.prepare(url) }
            try await Task.sleep(for: .milliseconds(2))
            t.cancel()
            _ = await t.result
        }
        #expect(FileManager.default.fileExists(atPath: try await ForeignMedia.prepare(url).url.path))
    }

    @Test("Sound that ends long before the picture doesn't stop an MKV from opening")
    func shortSoundtrack() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        var spec = FixtureFactory.VideoSpec()
        spec.width = 640
        spec.height = 360
        spec.duration = 20
        spec.audioTracks = 1
        let source = dir.appendingPathComponent("long.mp4"), mkv = dir.appendingPathComponent("short.mkv"), movie = dir.appendingPathComponent("out.mov")
        try await FixtureFactory.makeVideo(at: source, spec: spec)
        try await MatroskaFixture.make(from: source, to: mkv) // the whole soundtrack, as a check on the limit itself
        _ = try Remuxer(demuxer: MatroskaDemuxer(url: mkv), output: movie, maxQueuedBytes: 50_000, maxQueuedSamples: 100, reopen: { try MatroskaDemuxer(url: mkv) }).run(progress: { _ in }) { false }
        #expect(abs(try await audioLength(movie) - 20) < 0.1)

        var o = MatroskaFixture.Options()
        o.audioUntil = 1
        try await MatroskaFixture.make(from: source, to: mkv, options: o)
        _ = try Remuxer(demuxer: MatroskaDemuxer(url: mkv), output: movie, maxQueuedBytes: 50_000, maxQueuedSamples: 100, reopen: { try MatroskaDemuxer(url: mkv) }).run(progress: { _ in }) { false }
        let probe = try await OutputProbe(movie)
        #expect(abs(probe.duration - 20) < 0.1)
        #expect(abs(try await audioLength(movie) - 1) < 0.1)
    }

    func audioLength(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first?.load(.timeRange).duration.seconds ?? 0
    }

    // MARK: - Output files

    static func writeImage(_ url: URL, side: Int, type: UTType) throws {
        let ctx = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    @Test("Files that differ only in their extension convert side by side without mixing up")
    func sameNameJobs() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let types: [(String, UTType)] = [("png", .png), ("jpg", .jpeg), ("tiff", .tiff), ("bmp", .bmp), ("gif", .gif)]
        var sides: Set<Int> = []
        for round in 0..<6 {
            for (i, t) in types.enumerated() {
                let side = 64 + round * 160 + i * 32
                sides.insert(side)
                try Self.writeImage(dir.appendingPathComponent("photo\(round).\(t.0)"), side: side, type: t.1)
            }
        }
        let results = try await withThrowingTaskGroup(of: URL.self) { group in
            for round in 0..<6 {
                for t in types {
                    let source = dir.appendingPathComponent("photo\(round).\(t.0)")
                    group.addTask { try await TestEnv.run([source], preset: TestEnv.preset("heic"), folder: dir).outputURL }
                }
            }
            return try await group.reduce(into: [URL]()) { $0.append($1) }
        }
        #expect(Set(results).count == 30)
        #expect(Set(results.compactMap { MediaAnalyzer.analyzeImage($0)?.width }) == sides)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.contains(".transcode-partial") })
    }

    @Test("A name too long for the disk is shortened, not refused after the conversion")
    func longName() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent(String(repeating: "é", count: 82) + ".png")
        try Self.writeImage(source, side: 64, type: .png)
        for _ in 0..<2 {
            let r = try await TestEnv.run([source], preset: TestEnv.preset("heic"), folder: dir)
            #expect(r.outputURL.lastPathComponent.utf8.count <= 255)
            #expect(FileManager.default.fileExists(atPath: r.outputURL.path))
        }
    }

    @Test("Merging with Replace Original on uses the usual name")
    func mergeName() async throws {
        let f = try await FixtureCache.shared.get()
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mp4"), b = dir.appendingPathComponent("b.mp4")
        try FileManager.default.copyItem(at: f.vfr, to: a)
        try FileManager.default.copyItem(at: f.vfr, to: b)
        let req = JobRequest(sources: [a, b], preset: TestEnv.preset("smart-hevc"), destination: OutputDestination(folder: dir, replaceOriginal: true), allowSoftware: true)
        let r = try await JobRunner.run(req, capabilities: TestEnv.caps, control: JobControl(), logDirectory: dir.appendingPathComponent("logs")) { _ in }
        #expect(!r.outputURL.lastPathComponent.contains("transcode-new"))
        #expect(FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path))
    }

    @Test("A cancelled split leaves no parts behind")
    func cancelledSplit() async throws {
        let f = try await FixtureCache.shared.get()
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let control = JobControl()
        await #expect(throws: TranscodeError.self) {
            _ = try await MediaSplitter.split(f.aac, rule: .duration(0.5), partURL: { i, _ in
                if i == 2 { control.cancel() }
                return dir.appendingPathComponent("part\(i).m4a")
            }, control: control)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test("A PDF isn't made without a word when one image can't be read")
    func pdfWithBadImage() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("a.png"), bad = dir.appendingPathComponent("b.png")
        try Self.writeImage(good, side: 32, type: .png)
        try Data("not an image".utf8).write(to: bad)
        #expect(throws: TranscodeError.self) {
            _ = try ImagePipeline.makePDF(from: [good, bad], to: dir.appendingPathComponent("out.pdf"), settings: TestEnv.preset("pdf").settings)
        }
    }

    // MARK: - Smaller things

    @Test("Cancelling a paused queue reports that it's finished")
    func drainedAfterPausedCancel() async throws {
        let scheduler = JobScheduler(videoConcurrency: 1) { _, control, _ in
            while true {
                try control.checkpoint()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let preset = TestEnv.preset("smart-hevc")
        for _ in 0..<2 {
            await scheduler.enqueue(JobRequest(sources: [URL(fileURLWithPath: "/tmp/none.mov")], preset: preset, destination: OutputDestination(folder: URL(fileURLWithPath: "/tmp"))))
        }
        await scheduler.start()
        try await Task.sleep(for: .milliseconds(50))
        await scheduler.pauseAll()
        await scheduler.cancelAll()
        let drained = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await e in scheduler.events where e == .drained { return true }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(10)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(drained)
    }

    @Test("A black frame doesn't count as a frame without bars")
    func blackFrame() throws {
        let ctx = try #require(CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        #expect(CropDetector.bars(in: try #require(ctx.makeImage())) == nil)
    }

    @Test("Preset files with absurd numbers load with usable ones")
    func presetLimits() throws {
        let json = """
        {"formatVersion":1,"presets":[{"id":"x","name":"X","settings":{"video":{"keyframeInterval":1e300,"frameRate":{"mode":"constant","fps":1e300},
        "rate":{"mode":"averageBitrate","bitrateKbps":900000000000000},"resolution":{"mode":"exact","width":900000000000000,"height":-5}},
        "split":{"mode":"duration","minutes":1e-300}}}]}
        """
        let s = try #require(try PresetFile.decode(Data(json.utf8)).presets.first).settings
        #expect(s.video.keyframeInterval <= 86400 && s.video.frameRate.fps <= 1000)
        #expect(s.video.rate.bitrateKbps <= 10_000_000)
        #expect(s.video.resolution.width <= 65536 && s.video.resolution.height >= 2)
        #expect(s.split.minutes >= 0.01)
        for p in BuiltInPresets.all {
            let again = try #require(try PresetFile.decode(PresetFile(presets: [p]).encoded()).presets.first)
            #expect(again.settings == p.settings, "\(p.id)")
        }
        #expect(TargetSize.megabytes(1e300).bytes > 0)
    }

    @Test("Subtitles saved in the old Windows encoding keep their accents")
    func subtitleEncoding() throws {
        let text = "1\n00:00:01,000 --> 00:00:02,000\nÇa va très bien\n"
        for encoding in [String.Encoding.windowsCP1252, .utf8, .utf16] {
            let data = try #require(text.data(using: encoding))
            #expect(SubtitleParser.parse(SubtitleParser.decode(data)).first?.text == "Ça va très bien")
        }
    }
}
