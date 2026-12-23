import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import Testing
@testable import TranscodeCore
import TranscodeFixtures
import UniformTypeIdentifiers

@Suite("FLAC, Ogg Opus, MKV output, splitting and contact sheets", .serialized)
struct OutputFormatTests {
    static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TranscodeOutputFormats-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func file(_ name: String) -> URL { Self.directory.appendingPathComponent(name) }

    /// Re-encodes a file's first audio track into a CAF with AVAssetWriter (as the app's FLAC / Opus presets do).
    func makeCAF(from source: URL, format: AudioFormatID, name: String) async throws -> URL {
        let url = file(name)
        try? FileManager.default.removeItem(at: url)
        let asset = AVURLAsset(url: source)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: url, fileType: .caf)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: format, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])
        writer.add(input)
        #expect(reader.startReading())
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        while let s = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            input.append(s)
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
        return url
    }

    func audioDuration(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return 0 }
        return try await track.load(.timeRange).duration.seconds
    }

    /// Decoded PCM frames of the first audio track.
    func decodedFrames(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000])
        reader.add(out)
        reader.startReading()
        var n = 0
        while let s = out.copyNextSampleBuffer() { n += CMSampleBufferGetNumSamples(s) }
        #expect(reader.status == .completed, "\(String(describing: reader.error))")
        return n
    }

    func artwork() throws -> Data {
        let ctx = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    static let tags = RewrapMetadata(title: "Output Title", artist: "Some Artist", album: "An Album", year: "2024", comment: "Made by tests")

    // MARK: - FLAC

    @Test("FLAC from a CAF opens in AVFoundation with the right length and tags")
    func flac() async throws {
        let f = try await FixtureCache.shared.get()
        let caf = try await makeCAF(from: f.h264_1080, format: kAudioFormatFLAC, name: "flac.caf")
        let out = file("out.flac")
        var meta = Self.tags
        meta.artwork = try artwork()
        try ContainerRewriter.writeFLAC(fromCAF: caf, to: out, metadata: meta)

        let source = try await audioDuration(f.h264_1080)
        let duration = try await audioDuration(out)
        #expect(abs(duration - source) < 0.02, "FLAC lasts \(duration) s, the source audio \(source) s")
        #expect(abs(Double(try await decodedFrames(out)) / 48000 - source) < 0.02)

        // Parse the metadata blocks back.
        let data = try Data(contentsOf: out)
        #expect(data.starts(with: Array("fLaC".utf8)))
        var i = 4
        var types: [UInt8] = []
        var sawLast = false
        var comments: [String] = []
        var streamInfo = Data()
        while i + 4 <= data.count, !sawLast {
            let type = data[i] & 0x7F
            sawLast = data[i] & 0x80 != 0
            let n = Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
            let body = data.subdata(in: (i + 4)..<(i + 4 + n))
            types.append(type)
            if type == 0 { streamInfo = body }
            if type == 4 {
                var c = ByteCursor(body)
                let vendor = Int(c.uintLE(4) ?? 0)
                _ = c.bytes(vendor)
                for _ in 0..<(c.uintLE(4) ?? 0) {
                    let len = Int(c.uintLE(4) ?? 0)
                    comments.append(String(decoding: c.bytes(len) ?? Data(), as: UTF8.self))
                }
            }
            i += 4 + n
        }
        #expect(types == [0, 4, 6])
        #expect(sawLast)
        #expect(data[i] == 0xFF && data[i + 1] & 0xFE == 0xF8, "frames follow the last metadata block")
        #expect(comments.contains("TITLE=Output Title") && comments.contains("ARTIST=Some Artist") && comments.contains("DATE=2024"))
        let total = Int(streamInfo[13] & 0x0F) << 32 | Int(streamInfo[14]) << 24 | Int(streamInfo[15]) << 16 | Int(streamInfo[16]) << 8 | Int(streamInfo[17])
        #expect(abs(Double(total) / 48000 - source) < 0.02)

        // AVFoundation lists FLAC tags (and the PICTURE block) as Vorbis comments.
        var tags: [String: String] = [:]
        var picture = false
        for item in try await AVURLAsset(url: out).load(.metadata) {
            guard let id = item.identifier?.rawValue else { continue }
            if id == "vorb/METADATA_BLOCK_PICTURE" { picture = try await item.load(.dataValue)?.starts(with: [0xFF, 0xD8]) == true }
            if let v = try await item.load(.stringValue) { tags[id] = v }
        }
        #expect(tags["vorb/TITLE"] == "Output Title")
        #expect(tags["vorb/ALBUM"] == "An Album")
        #expect(picture, "cover art readable")
    }

    // MARK: - Ogg Opus

    @Test("Ogg Opus from a CAF opens through Transcode's reader with the right length and title")
    func oggOpus() async throws {
        let f = try await FixtureCache.shared.get()
        let caf = try await makeCAF(from: f.h264_1080, format: kAudioFormatOpus, name: "opus.caf")
        let out = file("out.opus")
        var meta = Self.tags
        meta.artwork = try artwork()
        try ContainerRewriter.writeOggOpus(fromCAF: caf, to: out, metadata: meta)

        let demuxer = try OggDemuxer(url: out)
        #expect(demuxer.title == "Output Title")
        #expect(demuxer.tracks.first?.codecID == "A_OPUS")
        #expect(demuxer.tracks.first?.channels == 2)
        let source = try await audioDuration(f.h264_1080)
        #expect(abs((demuxer.duration ?? 0) - source) < 0.03)

        // Every page's CRC is valid and granules increase; the last page ends the stream.
        let data = try Data(contentsOf: out)
        var i = 0
        var granules: [Int64] = []
        var lastFlags: UInt8 = 0
        while i + 27 <= data.count {
            #expect(data[i..<(i + 4)].elementsEqual("OggS".utf8))
            let segments = Int(data[i + 26])
            let size = data[(i + 27)..<(i + 27 + segments)].reduce(0) { $0 + Int($1) }
            var page = data.subdata(in: i..<(i + 27 + segments + size))
            let stored = page[22..<26].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            #expect(OggCRC.checksum(page) == stored)
            granules.append(page[6..<14].enumerated().reduce(Int64(0)) { $0 | Int64($1.element) << (8 * Int64($1.offset)) })
            lastFlags = page[5]
            i += page.count
        }
        #expect(i == data.count)
        #expect(lastFlags & 0x04 != 0)
        let audioGranules = granules.filter { $0 > 0 }
        #expect(zip(audioGranules, audioGranules.dropFirst()).allSatisfy { $0 < $1 })

        let prepared = try await ForeignMedia.prepare(out)
        #expect(abs(try await audioDuration(prepared.url) - source) < 0.03)
        let common = try await AVURLAsset(url: prepared.url).load(.commonMetadata)
        let title = try await AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
        #expect(title == "Output Title")
    }

    // MARK: - Matroska

    struct VideoSample { var pts: Double; var dts: Double; var key: Bool }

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
            let attachments = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            samples.append(VideoSample(pts: CMSampleBufferGetPresentationTimeStamp(s).seconds, dts: CMSampleBufferGetDecodeTimeStamp(s).seconds, key: !notSync))
        }
        #expect(reader.status == .completed)
        return samples
    }

    /// Same frames, same presentation times (relative to the first), sane decode order.
    func expectSameVideo(_ source: URL, _ copy: URL, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let a = try await videoSamples(source)
        let b = try await videoSamples(copy)
        #expect(a.count == b.count, "frame count \(b.count) vs \(a.count)", sourceLocation: sourceLocation)
        let pa = a.map(\.pts).sorted(), pb = b.map(\.pts).sorted()
        let fa = pa.first ?? 0, fb = pb.first ?? 0
        let worst = zip(pa, pb).map { abs(($0 - fa) - ($1 - fb)) }.max() ?? 0
        #expect(worst < 0.002, "presentation times differ by up to \(worst) s", sourceLocation: sourceLocation)
        #expect(zip(b, b.dropFirst()).allSatisfy { $0.dts < $1.dts }, sourceLocation: sourceLocation)
        #expect(b.first?.key == true, sourceLocation: sourceLocation)
    }

    /// Top-level Segment children: (id, offset relative to the segment data, payload).
    func segmentChildren(_ url: URL) throws -> [(id: UInt32, position: Int, data: Data)] {
        let data = try Data(contentsOf: url)
        var c = ByteCursor(data)
        guard let (ebml, _, _) = c.vint(keepMarker: true), ebml == 0x1A45_DFA3, let (n, _, _) = c.vint(keepMarker: false) else { return [] }
        _ = c.bytes(Int(n))
        guard let (seg, _, _) = c.vint(keepMarker: true), seg == 0x1853_8067, let (segSize, _, _) = c.vint(keepMarker: false) else { return [] }
        let start = c.offset
        #expect(start + Int(segSize) == data.count, "Segment size covers the whole file")
        var out: [(UInt32, Int, Data)] = []
        while !c.isAtEnd {
            let pos = c.offset - start
            guard let (id, _, _) = c.vint(keepMarker: true), let (size, _, _) = c.vint(keepMarker: false), let payload = c.bytes(Int(size)) else { break }
            out.append((UInt32(id), pos, payload))
        }
        return out
    }

    func expectIndexes(_ url: URL, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let children = try segmentChildren(url)
        let byPosition = Dictionary(children.map { ($0.position, $0.id) }, uniquingKeysWith: { a, _ in a })
        let seekHead = try #require(children.first { $0.id == 0x114D_9B74 }, sourceLocation: sourceLocation)
        var targets: [UInt32: Int] = [:]
        for seek in MatroskaDemuxer.children(seekHead.data) where seek.id == 0x4DBB {
            let kids = MatroskaDemuxer.children(seek.data)
            let id = UInt32(MatroskaDemuxer.uint(kids.first { $0.id == 0x53AB }!.data))
            targets[id] = Int(MatroskaDemuxer.uint(kids.first { $0.id == 0x53AC }!.data))
        }
        for (id, pos) in targets { #expect(byPosition[pos] == id, "SeekHead entry \(String(id, radix: 16))", sourceLocation: sourceLocation) }
        #expect(targets.keys.contains(0x1C53_BB6B), "SeekHead points to the Cues", sourceLocation: sourceLocation)
        let cues = try #require(children.first { $0.id == 0x1C53_BB6B }, sourceLocation: sourceLocation)
        let points = MatroskaDemuxer.children(cues.data).filter { $0.id == 0xBB }
        #expect(!points.isEmpty, sourceLocation: sourceLocation)
        for p in points {
            let pos = MatroskaDemuxer.children(p.data).first { $0.id == 0xB7 }.map { MatroskaDemuxer.children($0.data) }?.first { $0.id == 0xF1 }
            #expect(pos.map { byPosition[Int(MatroskaDemuxer.uint($0.data))] } == 0x1F43_B675, "cue points at a Cluster", sourceLocation: sourceLocation)
        }
    }

    @Test("MKV from H.264 + AAC keeps frames, timing, audio length, chapters, subtitles and languages")
    func matroskaRich() async throws {
        let f = try await FixtureCache.shared.get()
        let out = file("rich.mkv")
        var meta = Self.tags
        meta.artwork = try artwork()
        var reported: [Double] = []
        try await ContainerRewriter.writeMatroska(fromMovie: f.rich, to: out, metadata: meta) { reported.append($0) }
        #expect(reported.last == 1)
        let control = JobControl()
        control.cancel()
        await #expect(throws: TranscodeError.cancelled) {
            try await ContainerRewriter.writeMatroska(fromMovie: f.rich, to: file("cancelled.mkv"), metadata: RewrapMetadata(), control: control)
        }
        try expectIndexes(out)

        let demuxer = try MatroskaDemuxer(url: out)
        #expect(demuxer.title == "Output Title")
        #expect(demuxer.chapters.map(\.title) == ["Opening", "Middle", "Ending"])
        #expect(demuxer.chapters.map { ($0.start * 1000).rounded() } == [0, 1000, 2000])
        #expect(demuxer.tracks.map(\.codecID) == ["V_MPEG4/ISO/AVC", "A_AAC", "A_AAC", "S_TEXT/UTF8"])
        #expect(demuxer.tracks.filter { $0.kind == .audio }.map(\.language) == ["eng", "fra"])
        #expect(abs((demuxer.duration ?? 0) - 3) < 0.05)

        let prepared = try await ForeignMedia.prepare(out)
        try await expectSameVideo(f.rich, prepared.url)
        let source = try await audioDuration(f.rich)
        let copy = try await audioDuration(prepared.url)
        #expect(abs(copy - source) < 0.025, "audio lasts \(copy) s, the source \(source) s")
        let info = try await MediaAnalyzer.analyze(out)
        #expect(info.chapters.map(\.title) == ["Opening", "Middle", "Ending"])
        let sub = try #require(info.subtitles.first)
        let cues = try await SubtitleParser.readEmbedded(asset: AVURLAsset(url: prepared.url), trackID: sub.trackID)
        #expect(cues.map(\.text).filter { !$0.isEmpty } == ["Hello there", "General Kenobi"])
        if let first = cues.first(where: { !$0.text.isEmpty }) { #expect(abs(first.start - 0.2) < 0.01) }
    }

    @Test("MKV keeps B-frame HEVC in order with exact timestamps, and A/V sync")
    func matroskaBFrames() async throws {
        let f = try await FixtureCache.shared.get()
        let hevc = try await TestEnv.run(f.h264_1080, "smart-hevc").outputURL
        for (name, source) in [("h264.mkv", f.h264_1080), ("hevc.mkv", hevc), ("hlg.mkv", f.hevcHLG), ("prores.mkv", f.prores)] {
            let out = file(name)
            try await ContainerRewriter.writeMatroska(fromMovie: source, to: out, metadata: RewrapMetadata())
            try expectIndexes(out)
            if source == f.hevcHLG {
                // Colour element → the prepared movie is tagged HLG / BT.2020 again.
                let probe = try await OutputProbe(try await ForeignMedia.prepare(out).url)
                #expect(probe.extensionValue(kCMFormatDescriptionExtension_TransferFunction) == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String))
                #expect(probe.extensionValue(kCMFormatDescriptionExtension_ColorPrimaries) == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String))
            }
            let prepared = try await ForeignMedia.prepare(out)
            try await expectSameVideo(source, prepared.url)
            let a = try await audioDuration(source), b = try await audioDuration(prepared.url)
            #expect(abs(a - b) < 0.025, "\(name): audio lasts \(b) s, the source \(a) s")
            // Audio and video start together, as in the source movie.
            let asset = AVURLAsset(url: prepared.url)
            let v = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let au = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let vs = try await v.load(.timeRange).start.seconds, avs = try await au.load(.timeRange).start.seconds
            #expect(abs(vs - avs) < 0.005, "\(name): video starts at \(vs), audio at \(avs)")
        }
    }

    /// Audio-only movie in another codec, encoded by AVAssetWriter from the fixture's audio.
    func makeAudioMovie(_ format: AudioFormatID, type: AVFileType, name: String, extra: [String: Any] = [:]) async throws -> URL? {
        let f = try await FixtureCache.shared.get()
        let url = file(name)
        try? FileManager.default.removeItem(at: url)
        let asset = AVURLAsset(url: f.h264_1080)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2]
        settings.merge(extra) { $1 }
        guard writer.canApply(outputSettings: settings, forMediaType: .audio) else { return nil }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        reader.startReading()
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        while let s = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            input.append(s)
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }

    @Test("MKV carries Opus, FLAC, ALAC and PCM audio with the right length", arguments: [
        ("A_OPUS", kAudioFormatOpus), ("A_FLAC", kAudioFormatFLAC), ("A_ALAC", kAudioFormatAppleLossless), ("A_PCM/INT/LIT", kAudioFormatLinearPCM),
    ])
    func matroskaAudio(codecID: String, format: AudioFormatID) async throws {
        var extra: [String: Any] = [:]
        if format == kAudioFormatLinearPCM {
            extra = [AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        }
        if format == kAudioFormatAppleLossless { extra = [AVEncoderBitDepthHintKey: 16] }
        var source: URL?
        for type in [AVFileType.mp4, .mov] where source == nil {
            source = try await makeAudioMovie(format, type: type, name: "audio-\(format).\(type == .mp4 ? "mp4" : "mov")", extra: extra)
        }
        let movie = try #require(source, "AVAssetWriter can't write \(codecID)")
        let out = file("audio-\(format).mkv")
        try await ContainerRewriter.writeMatroska(fromMovie: movie, to: out, metadata: RewrapMetadata(title: "Audio"))
        try expectIndexes(out)
        let demuxer = try MatroskaDemuxer(url: out)
        #expect(demuxer.tracks.first?.codecID == codecID)
        let prepared = try await ForeignMedia.prepare(out)
        let a = try await audioDuration(movie), b = try await audioDuration(prepared.url)
        #expect(abs(a - b) < 0.025, "\(codecID): audio lasts \(b) s, the source \(a) s")
    }

    // MARK: - Splitting

    func longVideo() async throws -> URL {
        let url = file("ten-seconds.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        // Five copies of the 2 s fixture back to back (keyframes about once a second), copied without re-encoding.
        let f = try await FixtureCache.shared.get()
        let clip = AVURLAsset(url: f.h264_1080)
        let comp = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
        for _ in 0..<5 { try await comp.insertTimeRange(range, of: clip, at: comp.duration) }
        let session = try #require(AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough))
        try await session.export(to: url, as: .mp4)
        return url
    }

    func duration(_ url: URL) async throws -> Double { try await AVURLAsset(url: url).load(.duration).seconds }

    /// Every part opens, starts on a keyframe that decodes, and the parts add up to the source.
    func expectPlayableParts(_ parts: [URL], total: Double, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var sum = 0.0
        for p in parts {
            sum += try await duration(p)
            let samples = try await videoSamples(p)
            #expect(samples.first?.key == true, "\(p.lastPathComponent) starts with a keyframe", sourceLocation: sourceLocation)
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: p))
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            _ = try await gen.image(at: .zero)
        }
        #expect(abs(sum - total) < 0.05, "parts add up to \(sum) s of \(total) s", sourceLocation: sourceLocation)
    }

    func partNamer(_ base: String) -> @Sendable (Int, Int) -> URL {
        let dir = Self.directory
        return { i, n in dir.appendingPathComponent("\(base)-\(i + 1)-of-\(n).mp4") }
    }

    @Test("Split by duration cuts at keyframes into parts that play on their own")
    func splitDuration() async throws {
        let source = try await longVideo()
        let parts = try await MediaSplitter.split(source, rule: .duration(3), partURL: partNamer("dur"))
        #expect(parts.count == 4)
        #expect(parts.first?.lastPathComponent == "dur-1-of-4.mp4")
        let lengths = try await parts.asyncMap { try await duration($0) }
        // Cuts snap to the nearest keyframe (about one a second).
        #expect(lengths.dropLast().allSatisfy { abs($0 - 3) < 0.55 }, "\(lengths)")
        try await expectPlayableParts(parts, total: try await duration(source))
        let audio = try await parts.asyncMap { try await audioDuration($0) }.reduce(0, +)
        #expect(abs(audio - (try await audioDuration(source))) < 0.05)
    }

    @Test("Split by size keeps every part under the limit")
    func splitSize() async throws {
        let source = try await longVideo()
        let limit = fileSize(source) / 3
        let parts = try await MediaSplitter.split(source, rule: .maxBytes(limit), partURL: partNamer("size"))
        #expect(parts.count >= 3)
        for p in parts { #expect(fileSize(p) <= limit, "\(p.lastPathComponent) is \(fileSize(p)) bytes, limit \(limit)") }
        try await expectPlayableParts(parts, total: try await duration(source))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: Self.directory.path).filter { $0.hasPrefix(".transcode-split") }
        #expect(leftovers.isEmpty)

        await #expect(throws: TranscodeError.self) {
            _ = try await MediaSplitter.split(source, rule: .maxBytes(20_000), partURL: self.partNamer("tiny"))
        }
    }

    @Test("Split by ranges starts each part at the keyframe before its start and titles it")
    func splitRanges() async throws {
        let source = try await longVideo()
        let parts = try await MediaSplitter.split(source, rule: .ranges([
            .init(start: 0.5, end: 2.5, title: "First"), .init(start: 4.2, end: 7, title: "Second"),
        ]), partURL: partNamer("range"))
        #expect(parts.count == 2)
        let lengths = try await parts.asyncMap { try await duration($0) }
        let asset = AVURLAsset(url: source)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let keys = try await MediaSplitter.syncTimes(track, in: asset, duration: try await asset.load(.duration)).map(\.seconds)
        let second = try #require(keys.last { $0 <= 4.2 })
        #expect(second > 3 && second <= 4.2)
        #expect(lengths.count == 2 && abs(lengths[0] - 2.5) < 0.02 && abs(lengths[1] - (7 - second)) < 0.02, "\(lengths)")
        for (p, title) in zip(parts, ["First", "Second"]) {
            let common = try await AVURLAsset(url: p).load(.commonMetadata)
            let t = try await AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
            #expect(t == title)
            #expect(try await videoSamples(p).first?.key == true)
        }
    }

    @Test("Audio-only files split at exact times")
    func splitAudio() async throws {
        let f = try await FixtureCache.shared.get()
        let dir = Self.directory
        let parts = try await MediaSplitter.split(f.aac, rule: .duration(0.5), partURL: { i, _ in dir.appendingPathComponent("audio-\(i).m4a") })
        #expect(parts.count == 4)
        let lengths = try await parts.asyncMap { try await audioDuration($0) }
        #expect(lengths.allSatisfy { abs($0 - 0.5) < 0.03 }, "\(lengths)")
        #expect(abs(lengths.reduce(0, +) - (try await audioDuration(f.aac))) < 0.03)
    }

    // MARK: - Contact sheet

    func pixels(_ url: URL) throws -> (width: Int, height: Int, spread: Double) {
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let w = 64, h = 64
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        let values = (0..<(w * h)).map { Double(data[$0 * 4]) }
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
        return (image.width, image.height, spread)
    }

    @Test("Contact sheet has the requested width and real frames, in landscape and portrait")
    func contactSheet() async throws {
        let f = try await FixtureCache.shared.get()
        for (source, format) in [(f.h264_1080, ContainerFormat.jpeg), (f.rotated, .png), (f.h264_1080, .heic)] {
            let info = try await MediaAnalyzer.analyze(source)
            let out = file("sheet-\(source.deletingPathExtension().lastPathComponent).\(format.fileExtension)")
            let settings = ContactSheetSettings(columns: 3, rows: 2, width: 1200, format: format)
            let bytes = try await ContactSheet.make(source: source, info: info, settings: settings, to: out)
            #expect(bytes == fileSize(out) && bytes > 1000)
            let p = try pixels(out)
            #expect(p.width == 1200)
            #expect(p.spread > 10, "the sheet shouldn't be a flat colour")
            let portrait = (info.primaryVideo?.displayHeight ?? 0) > (info.primaryVideo?.displayWidth ?? 0)
            // Two rows of three tiles: 16:9 tiles make a wide sheet, 9:16 ones a tall sheet.
            #expect(portrait ? p.height > p.width : p.height < p.width, "\(p.width)×\(p.height)")
        }
        #expect(ContactSheet.clock(5025) == "1:23:45")
        #expect(ContactSheet.clock(754) == "12:34")
    }
}

extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await transform(e)) }
        return out
    }
}
