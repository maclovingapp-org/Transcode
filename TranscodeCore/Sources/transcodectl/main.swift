import AVFoundation
import Foundation
import TranscodeCore
import TranscodeFixtures

/// Developer tool: fixtures, capability probe, conversions and benchmarks outside the app.
@main
struct TranscodeCtl {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else { usage(); exit(2) }
        args.removeFirst()
        do {
            switch cmd {
            case "fixtures": try await fixtures(args)
            case "probe": probe()
            case "convert": try await convert(args)
            case "bench": try await bench(args)
            case "export-presets": try exportPresets(args)
            case "analyze": try await analyze(args)
            case "fixture-variant":
                var sp = FixtureFactory.VideoSpec()
                sp.width = 1280; sp.height = 720; sp.fileType = args[0] == "mov" ? .mov : .m4v; sp.duration = 3
                sp.audioTracks = Int(args[1])!
                if args[2] == "1" { sp.chapters = [ChapterInfo(title: "A", start: 0, duration: 1), ChapterInfo(title: "B", start: 1, duration: 2)] }
                if args[3] == "1" { sp.subtitles = [SubtitleCue(start: 0.2, end: 1.2, text: "Hello")] }
                try await FixtureFactory.makeVideo(at: URL(fileURLWithPath: args[4]), spec: sp)
                print("ok")
            default: usage(); exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("error: \((error as? LocalizedError)?.errorDescription ?? "\(error)")\n".utf8))
            exit(1)
        }
    }

    static func usage() {
        print("""
        usage: transcodectl <command>
          fixtures <dir>                    generate the standard fixture set
          probe                             print this Mac's capabilities (JSON)
          analyze <file>                    print MediaInfo (JSON)
          convert <file> <preset-id> [out]  run one job
          bench [dir]                       1080p fast-path and 4K→1080p benchmarks
          export-presets <dir>              write built-in presets as JSON
        """)
    }

    static func fixtures(_ args: [String]) async throws {
        let dir = URL(fileURLWithPath: args.first ?? "Fixtures")
        let set = try await FixtureFactory.makeStandardSet(in: dir)
        for url in set.all { print(url.path) }
    }

    static func probe() {
        let caps = HardwareProbe.probe()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try! enc.encode(caps), as: UTF8.self))
    }

    static func analyze(_ args: [String]) async throws {
        guard let path = args.first else { usage(); exit(2) }
        let info = try await MediaAnalyzer.analyze(URL(fileURLWithPath: path))
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try enc.encode(info), as: UTF8.self))
    }

    static func convert(_ args: [String]) async throws {
        guard args.count >= 2 else { usage(); exit(2) }
        let src = URL(fileURLWithPath: args[0])
        guard let preset = BuiltInPresets.all.first(where: { $0.id == args[1] }) else {
            throw TranscodeError.invalidSettings("unknown preset \(args[1])")
        }
        let out = args.count > 2 ? URL(fileURLWithPath: args[2]) : src.deletingLastPathComponent()
        let caps = HardwareProbe.probe()
        let req = JobRequest(sources: [src], preset: preset, destination: OutputDestination(folder: out), allowSoftware: true)
        let r = try await JobRunner.run(req, capabilities: caps, control: JobControl(), logDirectory: out.appendingPathComponent("logs")) { p in
            FileHandle.standardError.write(Data(String(format: "\r%5.1f%%  %6.1f fps  ×%.1f  ", p.fraction * 100, p.framesPerSecond, p.speed).utf8))
        }
        print("\n\(r.outputURL.path)\n\(r.summary)\nencoder=\(r.encoderID ?? "-") hardware=\(r.usedHardwareEncoder.map { "\($0)" } ?? "-") ×\(String(format: "%.1f", r.speedMultiple)) realtime")
    }

    static func exportPresets(_ args: [String]) throws {
        let dir = URL(fileURLWithPath: args.first ?? ".")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for group in PresetGroup.allCases where group != .myPresets {
            let presets = BuiltInPresets.all.filter { $0.group == group }
            let data = try PresetFile(presets: presets).encoded()
            try data.write(to: dir.appendingPathComponent("\(group.rawValue).json"))
            print("\(group.rawValue).json: \(presets.count) presets")
        }
    }

    /// Benchmarks from spec §5.6, on longer synthetic clips so ×realtime is meaningful.
    static func bench(_ args: [String]) async throws {
        let dir = URL(fileURLWithPath: args.first ?? NSTemporaryDirectory()).appendingPathComponent("TranscodeBench")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let caps = HardwareProbe.probe()
        print("Machine: \(caps.chipName), \(caps.memoryGB) GB, Media Engines ≈ \(caps.mediaEngineCount)")

        let src1080 = dir.appendingPathComponent("bench-1080p-h264-30s.mp4")
        if !FileManager.default.fileExists(atPath: src1080.path) {
            var s = FixtureFactory.VideoSpec()
            s.duration = 30
            s.bitrate = 16_000_000
            print("Generating 30 s 1080p30 H.264…")
            try await FixtureFactory.makeVideo(at: src1080, spec: s)
        }
        let src4k = dir.appendingPathComponent("bench-2160p-hevc-20s.mp4")
        if !FileManager.default.fileExists(atPath: src4k.path) {
            var s = FixtureFactory.VideoSpec()
            s.width = 3840
            s.height = 2160
            s.codec = .hevc
            s.duration = 20
            s.bitrate = 40_000_000
            print("Generating 20 s 2160p30 HEVC…")
            try await FixtureFactory.makeVideo(at: src4k, spec: s)
        }

        func run(_ name: String, _ src: URL, _ preset: Preset) async throws {
            let out = dir.appendingPathComponent("out", isDirectory: true)
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let req = JobRequest(sources: [src], preset: preset, destination: OutputDestination(folder: out))
            let peakBox = PeakBox()
            let r = try await JobRunner.run(req, capabilities: caps, control: JobControl(), logDirectory: out.appendingPathComponent("logs")) { _ in
                peakBox.update(residentMemory())
            }
            let peak = peakBox.value
            print(String(format: "%@: ×%.1f realtime (%.2f s for %.0f s), %.0f fps, hardware=%@, encoder=%@, peak RSS %.0f MB",
                         name, r.speedMultiple, r.elapsed, r.mediaDuration, r.averageFPS,
                         r.usedHardwareEncoder.map { "\($0)" } ?? "-", r.encoderID ?? "-", Double(peak) / 1_048_576))
        }

        let srcClean = dir.appendingPathComponent("bench-1080p-h264-30s-light-grain.mp4")
        if !FileManager.default.fileExists(atPath: srcClean.path) {
            var s = FixtureFactory.VideoSpec()
            s.duration = 30
            s.bitrate = 12_000_000
            s.noise = 0.015
            print("Generating 30 s 1080p30 H.264 (light grain)…")
            try await FixtureFactory.makeVideo(at: srcClean, spec: s)
        }
        let smart = BuiltInPresets.all.first { $0.id == "smart-hevc" }!
        try await run("1080p H.264 → Smart HEVC (fast path, heavy grain)", src1080, smart)
        try await run("1080p H.264 → Smart HEVC (fast path, light grain)", srcClean, smart)
        var web = BuiltInPresets.all.first { $0.id == "web-share" }!
        web.settings.video.frameRate = .source
        try await run("4K HEVC → 1080p H.264 (scaled)", src4k, web)
    }

    static func residentMemory() -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int64(info.resident_size) : 0
    }
}

final class PeakBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: Int64 = 0
    var value: Int64 { lock.lock(); defer { lock.unlock() }; return v }
    func update(_ x: Int64) { lock.lock(); v = max(v, x); lock.unlock() }
}
