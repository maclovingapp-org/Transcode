import AppIntents
import Foundation
import TranscodeCore
import UniformTypeIdentifiers

/// A preset, as Shortcuts sees it.
struct PresetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    static let defaultQuery = PresetQuery()

    let id: String
    let name: String
    let summary: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(summary)")
    }

    init(_ p: Preset) {
        id = p.id
        name = p.name
        summary = p.summary
    }
}

struct PresetQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [PresetEntity] {
        await MainActor.run { AppModel.shared.presets.available.filter { identifiers.contains($0.id) }.map(PresetEntity.init) }
    }

    func suggestedEntities() async throws -> [PresetEntity] {
        await MainActor.run { AppModel.shared.presets.available.map(PresetEntity.init) }
    }
}

enum IntentRunner {
    /// Runs jobs directly (not through the UI queue) and returns the output files.
    static func run(_ files: [IntentFile], preset: Preset, overrides: JobOverrides = JobOverrides()) async throws -> [IntentFile] {
        let caps = HardwareProbe.probe()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Shortcuts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var outputs: [IntentFile] = []
        for file in files {
            let source: URL
            if let url = file.fileURL, FileManager.default.isReadableFile(atPath: url.path) {
                source = url
            } else {
                source = work.appendingPathComponent((file.filename as NSString).lastPathComponent)
                try file.data.write(to: source)
            }
            let req = JobRequest(sources: [source], preset: preset, overrides: overrides, destination: OutputDestination(folder: work),
                                 allowSoftware: true)
            let result = try await JobRunner.run(req, capabilities: caps, control: JobControl()) { _ in }
            outputs.append(IntentFile(fileURL: result.outputURL, filename: result.outputURL.lastPathComponent,
                                      type: UTType(filenameExtension: result.outputURL.pathExtension)))
        }
        return outputs
    }

    @MainActor
    static func preset(_ id: String) throws -> Preset {
        guard let p = AppModel.shared.presets.preset(id: id) else {
            throw TranscodeError.invalidSettings("the preset “\(id)” isn't available")
        }
        return p
    }
}

struct ConvertFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Convert Files with Preset"
    static let description = IntentDescription("Converts videos, audio or images with a Transcode preset using Apple's hardware encoders.")

    @Parameter(title: "Files", supportedContentTypes: [.movie, .audio, .image])
    var files: [IntentFile]

    @Parameter(title: "Preset")
    var preset: PresetEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$files) with \(\.$preset)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let p = try await IntentRunner.preset(preset.id)
        return .result(value: try await IntentRunner.run(files, preset: p))
    }
}

struct MakeVideoUnderSizeIntent: AppIntent {
    static let title: LocalizedStringResource = "Make Video Under Size"
    static let description = IntentDescription("Picks resolution, frame rate and bitrate so the video lands just under the size you choose.")

    @Parameter(title: "Video", supportedContentTypes: [.movie])
    var file: IntentFile

    @Parameter(title: "Megabytes", default: 25, inclusiveRange: (1, 100_000))
    var megabytes: Double

    static var parameterSummary: some ParameterSummary {
        Summary("Make \(\.$file) under \(\.$megabytes) MB")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let p = try await IntentRunner.preset("under-25")
        var o = JobOverrides()
        o.targetSize = .megabytes(megabytes)
        guard let out = try await IntentRunner.run([file], preset: p, overrides: o).first else {
            throw TranscodeError.writerFailed("no output")
        }
        return .result(value: out)
    }
}

struct ExtractAudioIntent: AppIntent {
    static let title: LocalizedStringResource = "Extract Audio"
    static let description = IntentDescription("Saves a video's soundtrack as AAC or Apple Lossless.")

    @Parameter(title: "Video", supportedContentTypes: [.movie])
    var file: IntentFile

    @Parameter(title: "Lossless", default: false)
    var lossless: Bool

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let p = try await IntentRunner.preset(lossless ? "audio-alac" : "audio-aac-256")
        guard let out = try await IntentRunner.run([file], preset: p).first else { throw TranscodeError.writerFailed("no output") }
        return .result(value: out)
    }
}

struct RemuxIntent: AppIntent {
    static let title: LocalizedStringResource = "Remux Video"
    static let description = IntentDescription("Changes a video's container without re-encoding. Instant and lossless.")

    enum Target: String, AppEnum {
        case mp4, mov
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Container"
        static let caseDisplayRepresentations: [Target: DisplayRepresentation] = [.mp4: "MP4", .mov: "MOV"]
    }

    @Parameter(title: "Video", supportedContentTypes: [.movie])
    var file: IntentFile

    @Parameter(title: "Container", default: .mp4)
    var container: Target

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let p = try await IntentRunner.preset(container == .mp4 ? "remux-mp4" : "remux-mov")
        guard let out = try await IntentRunner.run([file], preset: p).first else { throw TranscodeError.writerFailed("no output") }
        return .result(value: out)
    }
}

struct TranscodeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConvertFilesIntent(), phrases: ["Convert files with \(.applicationName)"],
                    shortTitle: "Convert Files", systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(intent: MakeVideoUnderSizeIntent(), phrases: ["Shrink a video with \(.applicationName)"],
                    shortTitle: "Make Under Size", systemImageName: "arrow.down.right.and.arrow.up.left")
        AppShortcut(intent: ExtractAudioIntent(), phrases: ["Extract audio with \(.applicationName)"],
                    shortTitle: "Extract Audio", systemImageName: "waveform")
        AppShortcut(intent: RemuxIntent(), phrases: ["Remux a video with \(.applicationName)"],
                    shortTitle: "Remux", systemImageName: "shippingbox")
    }
}
