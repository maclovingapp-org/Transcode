import AVFoundation
import CryptoKit
import Foundation

/// Opens containers macOS has no reader for (Matroska / WebM, Ogg, FLV) by rewrapping them, once, into a QuickTime movie in
/// the cache. Video is copied untouched, so this runs at disk speed. Every other part of Transcode (analysis,
/// thumbnails, preview, conversion) then reads that movie through AVFoundation as usual.
public enum ForeignMedia {
    /// Extensions handled here.
    public static let extensions: Set<String> = Set(["mkv", "mka", "mk3d", "webm", "ogg", "oga", "ogv", "opus", "spx", "flv"])
        .union(isoAliases)
    /// Adobe's F4V family is plain MP4 inside; AVFoundation only refuses it because of the extension.
    static let isoAliases: Set<String> = ["f4v", "f4a", "f4p", "f4b"]

    /// A prepared, AVFoundation-readable copy of a foreign file.
    public struct Prepared: Codable, Sendable, Hashable {
        public var url: URL
        /// "Matroska", "WebM", "Ogg" or "Flash Video".
        public var formatName: String
        /// Tracks that couldn't be carried over, in plain words.
        public var notes: [String]
    }

    /// Whether `url` needs preparing before AVFoundation can read it.
    public static func isForeign(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if extensions.contains(ext) { return true }
        if MediaAnalyzer.videoExtensions.contains(ext) || MediaAnalyzer.audioExtensions.contains(ext) { return false }
        return MatroskaDemuxer.sniff(url) || OggDemuxer.sniff(url) || FLVDemuxer.sniff(url)
    }

    /// The URL to open with AVFoundation: `url` itself for native files, the prepared copy for foreign ones.
    public static func readableURL(for url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        guard isForeign(url) else { return url }
        return try await prepare(url, progress: progress).url
    }

    /// The prepared copy if one already exists (no work is started). Cheap enough for UI code.
    public static func preparedURL(for url: URL) -> URL? {
        guard isForeign(url), let key = cacheKey(url) else { return nil }
        let movie = cacheDirectory.appendingPathComponent("\(key).mov")
        return FileManager.default.fileExists(atPath: movie.path) ? movie : nil
    }

    /// Prepares (or reuses) the QuickTime copy. Throws `UnsupportedReason` when nothing in the file can be decoded.
    public static func prepare(_ url: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Prepared {
        guard let key = cacheKey(url) else { throw TranscodeError.sourceMissing(url) }
        return try await RemuxCoordinator.shared.prepare(url, key: key, progress: progress)
    }

    public static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Transcode/Prepared", isDirectory: true)
    }

    /// Removes prepared copies not used for `maxAge`, then the least recently used ones until the cache fits `maxBytes`.
    public static func pruneCache(maxBytes: Int64 = 20 << 30, maxAge: TimeInterval = 3 * 86400) {
        pruneCache(in: cacheDirectory, maxBytes: maxBytes, maxAge: maxAge)
    }

    static func pruneCache(in cacheDirectory: URL, maxBytes: Int64, maxAge: TimeInterval) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let busy = PreparedFiles.shared.busy
        func isBusy(_ f: URL) -> Bool { busy.contains(String(f.lastPathComponent.prefix { $0 != "." })) }
        // Partial files from an interrupted run are never valid. One being written right now is another file's copy.
        for f in files where f.lastPathComponent.contains(".partial") && !isBusy(f) { try? fm.removeItem(at: f) }
        var entries: [(key: String, used: Date, bytes: Int64)] = []
        for json in files where json.pathExtension == "json" {
            let key = json.deletingPathExtension().lastPathComponent
            let movie = json.deletingPathExtension().appendingPathExtension("mov")
            let used = (try? json.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let bytes = Int64((try? movie.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            entries.append((key, used, bytes))
        }
        let referenced = Set(entries.map(\.key))
        for f in files where f.pathExtension == "mov" && !referenced.contains(f.deletingPathExtension().lastPathComponent) && !isBusy(f) {
            try? fm.removeItem(at: f)
        }
        entries.sort { $0.used > $1.used }
        var total: Int64 = 0
        for (i, e) in entries.enumerated() {
            total += e.bytes
            // The newest copy stays even when it's bigger than the whole budget, or a very large file could never be opened.
            if busy.contains(e.key) { continue }
            if Date().timeIntervalSince(e.used) > maxAge || (total > maxBytes && i > 0) {
                try? fm.removeItem(at: cacheDirectory.appendingPathComponent("\(e.key).mov"))
                try? fm.removeItem(at: cacheDirectory.appendingPathComponent("\(e.key).json"))
            }
        }
    }

    /// Identity of a source file version: path, size and modification date.
    static func cacheKey(_ url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let identity = "\(url.standardizedFileURL.path)|\(size)|\(mtime)|v2"
        return SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Picks the demuxer from the file's first bytes (not its extension).
    static func makeDemuxer(_ url: URL) throws -> ForeignDemuxer {
        if OggDemuxer.sniff(url) { return try OggDemuxer(url: url) }
        if FLVDemuxer.sniff(url) { return try FLVDemuxer(url: url) }
        return try MatroskaDemuxer(url: url)
    }
}

/// Prepared copies that must not be removed: being written, or being read by a running job.
final class PreparedFiles: @unchecked Sendable {
    static let shared = PreparedFiles()
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    var busy: Set<String> { lock.withLock { Set(counts.keys) } }
    func retain(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
    func release(_ key: String) {
        lock.withLock {
            counts[key, default: 1] -= 1
            if counts[key] == 0 { counts[key] = nil }
        }
    }
}

extension ForeignMedia {
    /// Keeps the prepared copies of `urls` in the cache until released.
    struct Lease {
        private let keys: [String]
        init(_ urls: [URL]) {
            keys = urls.filter(ForeignMedia.isForeign).compactMap(ForeignMedia.cacheKey)
            keys.forEach(PreparedFiles.shared.retain)
        }
        func release() { keys.forEach(PreparedFiles.shared.release) }
    }
}

/// Runs remuxes off the cooperative pool, two at a time, and shares one run between callers asking for the same file.
actor RemuxCoordinator {
    static let shared = RemuxCoordinator()

    private struct Run {
        let id = UUID()
        let task: Task<ForeignMedia.Prepared, Error>
        var waiters = 0
    }

    private var inflight: [String: Run] = [:]
    /// Cancelled runs that are still cleaning up; a new run for the same file waits for them.
    private var stopping: [String: Task<ForeignMedia.Prepared, Error>] = [:]
    private var listeners: [String: [@Sendable (Double) -> Void]] = [:]
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let limit = 2

    func prepare(_ url: URL, key: String, progress: (@Sendable (Double) -> Void)?) async throws -> ForeignMedia.Prepared {
        let dir = ForeignMedia.cacheDirectory
        let movie = dir.appendingPathComponent("\(key).mov")
        let meta = dir.appendingPathComponent("\(key).json")
        if let data = try? Data(contentsOf: meta), let prepared = try? JSONDecoder().decode(ForeignMedia.Prepared.self, from: data),
           FileManager.default.fileExists(atPath: movie.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: meta.path)
            var p = prepared
            p.url = movie
            return p
        }
        if let progress { listeners[key, default: []].append(progress) }
        if inflight[key] == nil {
            let previous = stopping[key]
            inflight[key] = Run(task: Task {
                _ = await previous?.result
                await acquire()
                defer { release() }
                try Task.checkCancellation()
                PreparedFiles.shared.retain(key)
                defer { PreparedFiles.shared.release(key) }
                return try await Self.remux(url, movie: movie, meta: meta) { f in
                    Task { await self.report(key, f) } // the coordinator is a process-wide singleton
                }
            })
        }
        inflight[key]?.waiters += 1
        guard let run = inflight[key] else { throw CancellationError() }
        defer {
            if inflight[key]?.id == run.id {
                inflight[key] = nil
                listeners[key] = nil
            }
        }
        return try await withTaskCancellationHandler { try await run.task.value } onCancel: {
            Task { await self.abandon(key, run: run.id) }
        }
    }

    /// One caller gave up. The run stops when nobody is waiting for it any more.
    private func abandon(_ key: String, run id: UUID) {
        guard var run = inflight[key], run.id == id else { return }
        run.waiters -= 1
        inflight[key] = run
        guard run.waiters <= 0 else { return }
        inflight[key] = nil
        listeners[key] = nil
        stopping[key] = run.task
        run.task.cancel()
        Task {
            _ = await run.task.result
            if inflight[key] == nil { stopping[key] = nil }
        }
    }

    private func report(_ key: String, _ fraction: Double) {
        for l in listeners[key] ?? [] { l(fraction) }
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }

    private nonisolated static func remux(_ url: URL, movie: URL, meta: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> ForeignMedia.Prepared {
        try FileManager.default.createDirectory(at: movie.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = movie.deletingPathExtension().appendingPathExtension("partial.mov")
        if ForeignMedia.isoAliases.contains(url.pathExtension.lowercased()) {
            return try await passthroughMP4(url, partial: partial, movie: movie, meta: meta)
        }
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ForeignMedia.Prepared, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let demuxer = try ForeignMedia.makeDemuxer(url)
                        let outcome = try Remuxer(demuxer: demuxer, output: partial, reopen: { try ForeignMedia.makeDemuxer(url) }).run(progress: progress) { cancelled.value }
                        try? FileManager.default.removeItem(at: movie)
                        try FileManager.default.moveItem(at: partial, to: movie)
                        let prepared = ForeignMedia.Prepared(url: movie, formatName: demuxer.formatName, notes: outcome.notes)
                        try JSONEncoder().encode(prepared).write(to: meta, options: .atomic)
                        ForeignMedia.pruneCache()
                        cont.resume(returning: prepared)
                    } catch {
                        try? FileManager.default.removeItem(at: partial)
                        cont.resume(throwing: Self.reason(for: error, url: url))
                    }
                }
            }
        } onCancel: {
            cancelled.value = true
        }
    }

    /// F4V: open as MP4 and pass every track straight through into the cached movie.
    private nonisolated static func passthroughMP4(_ url: URL, partial: URL, movie: URL, meta: URL) async throws -> ForeignMedia.Prepared {
        let asset = AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"])
        guard (try? await asset.load(.isReadable)) == true,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw UnsupportedReason(code: .unreadable, detail: "not a valid F4V/MP4 file")
        }
        try? FileManager.default.removeItem(at: partial)
        do {
            try await session.export(to: partial, as: .mov)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw UnsupportedReason(code: .unreadable, detail: error.localizedDescription)
        }
        try? FileManager.default.removeItem(at: movie)
        try FileManager.default.moveItem(at: partial, to: movie)
        let prepared = ForeignMedia.Prepared(url: movie, formatName: "F4V", notes: [])
        try JSONEncoder().encode(prepared).write(to: meta, options: .atomic)
        return prepared
    }

    private nonisolated static func reason(for error: Error, url: URL) -> Error {
        switch error {
        case Remuxer.Failure.nothingUsable(let what):
            return UnsupportedReason(code: .undecodableCodec, detail: what.isEmpty ? "unknown codec" : what.joined(separator: ", "))
        case Remuxer.Failure.cancelled:
            return CancellationError()
        case Remuxer.Failure.writer(let message):
            return UnsupportedReason(code: .unreadable, detail: message)
        case let d as DemuxError:
            return UnsupportedReason(code: .unreadable, detail: d.description)
        default:
            return UnsupportedReason(code: .unreadable, detail: error.localizedDescription)
        }
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}
