import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import TranscodeCore
import TranscodeFixtures

@Suite("MKV, WebM, Ogg and FLV", .serialized)
struct ForeignMediaTests {
    static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TranscodeMKV-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func mkv(_ name: String, from source: URL, _ configure: (inout MatroskaFixture.Options) -> Void = { _ in }) async throws -> URL {
        var o = MatroskaFixture.Options()
        configure(&o)
        let url = Self.directory.appendingPathComponent(name)
        try await MatroskaFixture.make(from: source, to: url, options: o)
        return url
    }

    struct VideoSample { var pts: Double; var dts: Double }

    func videoSamples(_ url: URL) async throws -> [VideoSample] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out)
        reader.startReading()
        var samples: [VideoSample] = []
        while let s = out.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(s) > 0 else { continue }
            samples.append(VideoSample(pts: CMSampleBufferGetPresentationTimeStamp(s).seconds, dts: CMSampleBufferGetDecodeTimeStamp(s).seconds))
        }
        #expect(reader.status == .completed)
        return samples
    }

    func decodedFrameCount(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(out)
        reader.startReading()
        var n = 0
        while let s = out.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(s) != nil { n += 1 } }
        #expect(reader.status == .completed, "\(String(describing: reader.error))")
        return n
    }

    func firstAudioPTS(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out)
        reader.startReading()
        while let s = out.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(s) > 0 { return CMSampleBufferGetPresentationTimeStamp(s).seconds }
        }
        return 0
    }

    /// Where a track begins on the movie timeline (after its edit list).
    func movieStart(_ track: AVAssetTrack) async throws -> Double {
        let segments = try await track.load(.segments)
        return segments.first { !$0.isEmpty }?.timeMapping.target.start.seconds ?? 0
    }

    /// The prepared movie must keep the MKV's audio/video alignment exactly, and play audio from its first sample.
    func expectSync(mkv: URL, movie: URL, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let d = try ForeignMedia.makeDemuxer(mkv)
        var first: [ForeignTrack.Kind: Int64] = [:]
        while let p = try d.nextPacket() {
            guard let kind = d.tracks.first(where: { $0.number == p.track })?.kind else { continue }
            first[kind] = min(first[kind] ?? .max, p.pts)
        }
        let asset = AVURLAsset(url: movie)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first, sourceLocation: sourceLocation)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first, sourceLocation: sourceLocation)
        let expected = Double((first[.video] ?? 0) - (first[.audio] ?? 0)) / 1e9
        let actual = try await movieStart(video) - (try await movieStart(audio))
        #expect(abs(actual - expected) < 0.002, "video starts \(actual) s after audio; the MKV says \(expected) s", sourceLocation: sourceLocation)
        let audioSegment = try await audio.load(.segments).first { !$0.isEmpty }
        let trimmed = (audioSegment?.timeMapping.source.start.seconds ?? 0) - (try await firstAudioPTS(movie))
        #expect(abs(trimmed) < 0.002, "audio start trimmed by \(trimmed) s", sourceLocation: sourceLocation)
    }

    func audioDuration(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return 0 }
        return try await track.load(.timeRange).duration.seconds
    }

    @Test("H.264 + AAC MKV opens with chapters, subtitles and title, then converts")
    func basic() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("basic.mkv", from: f.h264_1080) {
            $0.chapters = [("Intro", 0), ("Middle", 1)]
            $0.subtitles = [(0.2, 0.9, "Bonjour"), (1.1, 1.8, "Au revoir")]
            $0.title = "Fixture title"
        }
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.sourceFormat == "Matroska")
        #expect(info.url == url)
        #expect(abs(info.duration - 2) < 0.1)
        let v = try #require(info.primaryVideo)
        #expect(v.codec == .h264)
        #expect(v.encodedWidth == 1920 && v.encodedHeight == 1080)
        #expect(abs(v.nominalFrameRate - 30) < 0.05)
        #expect(!v.isVariableFrameRate)
        #expect(info.audio.count == 1)
        #expect(info.audio.first?.languageCode == "eng")
        #expect(info.chapters.map(\.title) == ["Intro", "Middle"])
        #expect(info.subtitles.count == 1)
        #expect(info.subtitles.first?.languageCode == "fra") // Matroska's "fre" (ISO 639-2/B) → QuickTime's "fra"

        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        let cues = try await SubtitleParser.readEmbedded(asset: AVURLAsset(url: prepared), trackID: info.subtitles[0].trackID)
        #expect(cues.map(\.text).filter { !$0.isEmpty } == ["Bonjour", "Au revoir"])

        try await expectSync(mkv: url, movie: prepared)
        let r = try await TestEnv.run(url, "smart-hevc")
        let o = try await OutputProbe(r.outputURL)
        #expect(abs(o.duration - 2) < 0.1)
        #expect(o.codec == kCMVideoCodecType_HEVC)
        #expect(o.audio.count == 1)
        #expect(r.outputURL.lastPathComponent == "basic (Transcode).mp4")
        #expect(r.outputURL.deletingLastPathComponent() != prepared.deletingLastPathComponent(), "output must not land in the cache")
    }

    @Test("B-frame HEVC keeps every frame, in order, with valid decode times")
    func bFrames() async throws {
        let f = try await FixtureCache.shared.get()
        let hevc = try await TestEnv.run(f.h264_1080, "smart-hevc").outputURL
        let source = try await videoSamples(hevc)
        #expect(source.contains { s in source.contains { $0.dts > s.dts && $0.pts < s.pts } }, "fixture should reorder frames")
        let url = try await mkv("bframes.mkv", from: hevc)
        let prepared = try await ForeignMedia.prepare(url)
        let out = try await videoSamples(prepared.url)
        #expect(out.count == source.count)
        let a = source.map(\.pts).sorted()
        let b = out.map(\.pts).sorted()
        let firstA = a.first ?? 0
        let firstB = b.first ?? 0
        #expect(zip(a, b).allSatisfy { abs(($0 - firstA) - ($1 - firstB)) < 0.002 })
        #expect(zip(out, out.dropFirst()).allSatisfy { $0.dts < $1.dts }, "decode times must increase")
        #expect(out.allSatisfy { $0.dts <= $0.pts + 0.0001 }, "a frame can't be shown before it's decoded")
        try await expectSync(mkv: url, movie: prepared.url)
        #expect(try await decodedFrameCount(prepared.url) >= source.count)
    }

    @Test("WebM with unknown sizes, laced audio and BlockGroups", arguments: [MatroskaFixture.Lacing.xiph, .ebml, .fixed])
    func webm(lacing: MatroskaFixture.Lacing) async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("laced-\(lacing).webm", from: f.h264_1080) {
            $0.webm = true
            $0.unknownSizes = true
            $0.lacing = lacing
            $0.blockGroups = true
        }
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.sourceFormat == "WebM")
        #expect(abs(info.duration - 2) < 0.15)
        #expect(info.audio.count == 1)
        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        #expect(abs(try await audioDuration(prepared) - 2) < 0.1)
        #expect(try await videoSamples(prepared).count == (try await videoSamples(f.h264_1080)).count)
        #expect(try await decodedFrameCount(prepared) >= 60)
        try await expectSync(mkv: url, movie: prepared)
    }

    @Test("Opus audio is decoded with the right length")
    func opus() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("opus.webm", from: f.h264_1080) {
            $0.webm = true
            $0.opus = true
        }
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.audio.count == 1)
        #expect(info.audio.first?.channels == 2)
        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        #expect(abs(try await audioDuration(prepared) - (try await audioDuration(f.h264_1080))) < 0.03)
        let r = try await TestEnv.run(url, "smart-hevc")
        #expect(try await OutputProbe(r.outputURL).audio.count == 1)
    }

    @Test("Undecodable audio is skipped with a note; the video still opens")
    func dtsSkipped() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("dts.mkv", from: f.h264_1080) { $0.audioCodecID = "A_DTS" }
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.audio.isEmpty)
        #expect(info.notes?.contains { $0.contains("DTS") } == true)
    }

    @Test("VP8 video is refused with a specific message")
    func vp8() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("vp8.webm", from: f.h264_1080) {
            $0.webm = true
            $0.videoCodecID = "V_VP8"
        }
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .unsupported)
        #expect(info.unsupportedReason?.code == .undecodableCodec)
        #expect(info.unsupportedReason?.message.contains("VP8") == true)
        await #expect(throws: TranscodeError.self) { try await TestEnv.run(url, "smart-hevc") }
    }

    @Test("An unfinished download opens up to where it stops")
    func truncated() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("truncated.mkv", from: f.h264_1080) { $0.truncate = 0.6 }
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.duration > 0.5 && info.duration < 1.95)
    }

    @Test("A damaged MKV is reported as unreadable")
    func damaged() async throws {
        let f = try await FixtureCache.shared.get()
        let info = try await MediaAnalyzer.analyze(f.mkv)
        #expect(info.kind == .unsupported)
        #expect(info.unsupportedReason?.code == .unreadable)
    }

    @Test("ASS subtitles lose their styling codes")
    func assSubtitles() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("ass.mkv", from: f.h264_1080) {
            $0.subtitles = [(0.5, 1.5, "Bonjour")]
            $0.subtitleCodec = "S_TEXT/ASS"
        }
        let info = try await MediaAnalyzer.analyze(url)
        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        let cues = try await SubtitleParser.readEmbedded(asset: AVURLAsset(url: prepared), trackID: try #require(info.subtitles.first).trackID)
        #expect(cues.map(\.text).filter { !$0.isEmpty } == ["Bonjour"])
    }

    @Test("Prepared copies are reused, not rebuilt")
    func cacheReuse() async throws {
        let f = try await FixtureCache.shared.get()
        let url = try await mkv("reuse.mkv", from: f.h264_1080)
        let first = try await ForeignMedia.prepare(url)
        let modified = try FileManager.default.attributesOfItem(atPath: first.url.path)[.modificationDate] as? Date
        let second = try await ForeignMedia.prepare(url)
        #expect(first.url == second.url)
        #expect(try FileManager.default.attributesOfItem(atPath: second.url.path)[.modificationDate] as? Date == modified)
        #expect(try await ForeignMedia.readableURL(for: f.h264_1080) == f.h264_1080)
    }

    @Test("Decode timestamps rebuilt from presentation order")
    func dtsRebuilder() {
        // I0 P3 B1 B2 P6 B4 B5 in decode order.
        let r = DTSRebuilder()
        var out: [(Int64, Int64)] = []
        for pts in [0, 3, 1, 2, 6, 4, 5] as [Int64] {
            out += r.push(.init(data: Data(), pts: pts, key: pts == 0)).map { ($0.0.pts, $0.1) }
        }
        out += r.flush().map { ($0.0.pts, $0.1) }
        #expect(out.map(\.0) == [0, 3, 1, 2, 6, 4, 5])
        #expect(zip(out, out.dropFirst()).allSatisfy { $0.1 < $1.1 })
        #expect(out.allSatisfy { $0.1 <= $0.0 })
    }

    // MARK: Ogg

    @Test("Ogg Opus and Ogg FLAC open with the right length", arguments: [OggFixture.Codec.opus, .flac])
    func ogg(codec: OggFixture.Codec) async throws {
        let f = try await FixtureCache.shared.get()
        let url = Self.directory.appendingPathComponent(codec == .opus ? "fixture.opus" : "fixture-flac.ogg")
        try await OggFixture.make(codec, from: f.h264_1080, to: url)
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .audio, "\(String(describing: info.unsupportedReason))")
        #expect(info.sourceFormat == "Ogg")
        #expect(info.audio.first?.channels == 2)
        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        #expect(abs(try await audioDuration(prepared) - (try await audioDuration(f.h264_1080))) < 0.03)
        if codec == .opus { #expect(try await AVURLAsset(url: prepared).load(.commonMetadata).contains { $0.commonKey == .commonKeyTitle }) }
        let r = try await TestEnv.run(url, "smart-hevc")
        let o = try await OutputProbe(r.outputURL)
        #expect(o.audio.count == 1)
        #expect(abs(o.duration - 2) < 0.1)
    }

    @Test("Ogg Theora is refused with a specific message")
    func theora() async throws {
        let f = try await FixtureCache.shared.get()
        let url = Self.directory.appendingPathComponent("theora.ogv")
        try await OggFixture.make(.theora, from: f.h264_1080, to: url)
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .unsupported)
        #expect(info.unsupportedReason?.message.contains("Theora") == true)
    }

    // MARK: FLV

    @Test("FLV with H.264 (B-frames) and AAC keeps every frame and stays in sync")
    func flv() async throws {
        let f = try await FixtureCache.shared.get()
        let url = Self.directory.appendingPathComponent("fixture.flv")
        try await FLVFixture.make(from: f.h264_1080, to: url)
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video, "\(String(describing: info.unsupportedReason))")
        #expect(info.sourceFormat == "Flash Video")
        #expect(info.primaryVideo?.encodedWidth == 1920)
        #expect(abs((info.primaryVideo?.nominalFrameRate ?? 0) - 30) < 0.05)
        #expect(info.audio.count == 1)
        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        let source = try await videoSamples(f.h264_1080)
        let out = try await videoSamples(prepared)
        #expect(out.count == source.count)
        #expect(zip(out, out.dropFirst()).allSatisfy { $0.dts < $1.dts })
        #expect(try await decodedFrameCount(prepared) >= source.count)
        try await expectSync(mkv: url, movie: prepared)
        let r = try await TestEnv.run(url, "smart-hevc")
        #expect(try await OutputProbe(r.outputURL).codec == kCMVideoCodecType_HEVC)
    }

    @Test("FLV with MP3 audio: frames split and decoded")
    func flvMP3() async throws {
        let f = try await FixtureCache.shared.get()
        let url = Self.directory.appendingPathComponent("mp3.flv")
        try await FLVFixture.make(from: f.h264_1080, to: url, audio: .mp3)
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.audio.first?.sampleRate == 44100)
        let prepared = try #require(ForeignMedia.preparedURL(for: url))
        let frames = Double(Int((2 * 44100 / 1152 / 2.0).rounded(.up)) * 2)
        #expect(abs(try await audioDuration(prepared) - frames * 1152 / 44100) < 0.05)
    }

    @Test("FLV with Sorenson Spark video is refused with a specific message")
    func flvSorenson() async throws {
        let f = try await FixtureCache.shared.get()
        let url = Self.directory.appendingPathComponent("sorenson.flv")
        try await FLVFixture.make(from: f.h264_1080, to: url, audio: .none, sorenson: true)
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .unsupported)
        #expect(info.unsupportedReason?.message.contains("Sorenson") == true)
    }

    @Test("F4V (MP4 with Adobe's extension) opens")
    func f4v() async throws {
        let f = try await FixtureCache.shared.get()
        let url = Self.directory.appendingPathComponent("fixture.f4v")
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: f.h264_1080, to: url)
        let info = try await MediaAnalyzer.analyze(url)
        #expect(info.kind == .video)
        #expect(info.sourceFormat == "F4V")
        #expect(abs(info.duration - 2) < 0.05)
        #expect(info.audio.count == 1)
    }

    @Test("Opus packet durations from the TOC byte")
    func opusTOC() {
        #expect(ForeignCodecs.opusSamples(Data([0xF8])) == 960) // CELT FB 20 ms, one frame
        #expect(ForeignCodecs.opusSamples(Data([0xF9])) == 1920) // two frames
        #expect(ForeignCodecs.opusSamples(Data([0x08])) == 960) // SILK NB 20 ms
        #expect(ForeignCodecs.opusSamples(Data([0xFB, 0x03])) == 2880) // code 3, three frames
    }
}
