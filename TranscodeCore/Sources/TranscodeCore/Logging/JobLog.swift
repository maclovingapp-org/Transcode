import Foundation
import os

public enum TranscodeLog {
    public static let subsystem = "com.transcode"
    public static let pipeline = Logger(subsystem: subsystem, category: "pipeline")
    public static let scheduler = Logger(subsystem: subsystem, category: "scheduler")
    public static let capability = Logger(subsystem: subsystem, category: "capability")

    /// `~/Library/Logs/Transcode/` (inside the app container when sandboxed).
    public static var logsDirectory: URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return lib.appendingPathComponent("Logs/Transcode", isDirectory: true)
    }
}

/// Plain-text, per-job log with the resolved settings, encoder and timings.
public final class JobLog: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var lines: [String] = []
    private let start = Date()

    public init(jobID: JobID, name: String, directory: URL = TranscodeLog.logsDirectory) {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        let safe = name.replacingOccurrences(of: "/", with: "-").prefix(60)
        url = directory.appendingPathComponent("\(df.string(from: Date()))-\(safe)-\(jobID.uuidString.prefix(8)).log")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func write(_ line: String) {
        let t = String(format: "%7.3f", Date().timeIntervalSince(start))
        lock.lock()
        lines.append("[\(t)] \(line)")
        let text = lines.joined(separator: "\n") + "\n"
        lock.unlock()
        try? text.write(to: url, atomically: true, encoding: .utf8)
        TranscodeLog.pipeline.info("\(line, privacy: .public)")
    }
}
