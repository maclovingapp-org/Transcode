import AVFoundation
import Foundation
@testable import TranscodeCore
import TranscodeFixtures

/// Fixtures are generated once per test process into a temp folder.
actor FixtureCache {
    static let shared = FixtureCache()
    /// Shared by every caller: suites run at the same time, and two of them writing the same files gave truncated ones.
    private var task: Task<FixtureFactory.Set, Error>?

    func get() async throws -> FixtureFactory.Set {
        if let task { return try await task.value }
        let t = Task {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TranscodeFixtures-v3", isDirectory: true)
            return try await FixtureFactory.makeStandardSet(in: dir)
        }
        task = t
        return try await t.value
    }
}

enum TestEnv {
    static let caps: Capabilities = HardwareProbe.probe()
    static var hasHardwareHEVC: Bool { caps.encoder(.hevc)?.hasHardware ?? false }

    static func outputFolder(_ name: String = #function) -> URL {
        let safe = name.filter { $0.isLetter || $0.isNumber }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscodeTestOutput", isDirectory: true)
            .appendingPathComponent("\(safe)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func preset(_ id: String) -> Preset {
        BuiltInPresets.all.first { $0.id == id }!
    }

    static func run(_ sources: [URL], preset: Preset, overrides: JobOverrides = JobOverrides(), sidecars: [URL] = [],
                    folder: URL? = nil, control: JobControl = JobControl(), name: String = #function) async throws -> JobResult {
        let out = folder ?? outputFolder(name)
        let req = JobRequest(sources: sources, sidecars: sidecars, preset: preset, overrides: overrides,
                             destination: OutputDestination(folder: out), allowSoftware: true)
        return try await JobRunner.run(req, capabilities: caps, control: control,
                                       logDirectory: out.appendingPathComponent("logs")) { _ in }
    }

    static func run(_ source: URL, _ presetID: String, overrides: JobOverrides = JobOverrides(), sidecars: [URL] = [],
                    name: String = #function) async throws -> JobResult {
        try await run([source], preset: preset(presetID), overrides: overrides, sidecars: sidecars, name: name)
    }
}

struct OutputProbe {
    let asset: AVURLAsset
    let duration: Double
    let video: AVAssetTrack?
    let videoFormat: CMFormatDescription?
    let audio: [AVAssetTrack]
    let subtitles: [AVAssetTrack]
    let chapters: Int

    init(_ url: URL) async throws {
        asset = AVURLAsset(url: url)
        duration = try await asset.load(.duration).seconds
        video = try await asset.loadTracks(withMediaType: .video).first
        videoFormat = try await video?.load(.formatDescriptions).first
        audio = try await asset.loadTracks(withMediaType: .audio)
        let subs = try await asset.loadTracks(withMediaType: .subtitle)
        let legible = try await asset.loadTracks(withMediaCharacteristic: .legible)
        subtitles = subs.isEmpty ? legible.filter { $0.mediaType != .text } : subs
        chapters = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en", "und"]))?.count ?? 0
    }

    var dimensions: CMVideoDimensions? { videoFormat.map(CMVideoFormatDescriptionGetDimensions) }
    var codec: FourCharCode? { videoFormat.map(CMFormatDescriptionGetMediaSubType) }

    func extensionValue(_ key: CFString) -> String? {
        guard let fd = videoFormat, let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] else { return nil }
        return ext[key as String] as? String
    }

    func transform() async throws -> CGAffineTransform { try await video?.load(.preferredTransform) ?? .identity }

    func frameCount() async throws -> Int {
        guard let video else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        reader.add(out)
        reader.startReading()
        var n = 0
        while let s = out.copyNextSampleBuffer() { n += CMSampleBufferGetNumSamples(s) }
        return n
    }
}
