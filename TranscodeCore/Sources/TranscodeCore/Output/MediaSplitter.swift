import AVFoundation
import CoreMedia
import Foundation

/// Splits an MP4 / MOV / M4V / M4A file into parts without re-encoding (passthrough export).
///
/// Video is cut at sync samples, so every part starts with a keyframe and plays on its own; audio-only files are
/// cut at the exact times. Consecutive parts are contiguous: their durations add up to the source's.
public enum MediaSplitter {
    public struct SplitRange: Codable, Sendable, Hashable {
        public var start: Double
        public var end: Double
        /// Becomes the part's title tag.
        public var title: String?

        public init(start: Double, end: Double, title: String? = nil) {
            self.start = start
            self.end = end
            self.title = title
        }
    }

    public enum Rule: Sendable, Hashable {
        /// Seconds per part.
        case duration(Double)
        /// Largest allowed part size in bytes.
        case maxBytes(Int64)
        /// Explicit ranges; video starts move back to the keyframe at or before them.
        case ranges([SplitRange])
    }

    /// Writes the parts to `partURL(index, count)` (index from 0) and returns them in order.
    public static func split(_ source: URL, rule: Rule, partURL: @Sendable (_ index: Int, _ count: Int) -> URL,
                             control: JobControl? = nil) async throws -> [URL] {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard (try? await asset.load(.isReadable)) == true else { throw TranscodeError.sourceMissing(source) }
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0 else { throw TranscodeError.invalidSettings("the file has no duration to split") }
        let video = try await asset.loadTracks(withMediaType: .video).first
        var keyframes: [CMTime]?
        if let video { keyframes = try await syncTimes(video, in: asset, duration: duration) }
        let fileType = try await outputType(source, asset: asset, hasVideo: video != nil)
        let metadata = (try? await asset.load(.metadata)) ?? []
        let job = Job(asset: asset, duration: duration, keyframes: keyframes, fileType: fileType, metadata: metadata, control: control)

        switch rule {
        case .duration(let seconds):
            guard seconds > 0 else { throw TranscodeError.invalidSettings("a part length of \(seconds) s") }
            var cuts: [CMTime] = []
            let count = Int((duration.seconds / seconds - 1e-6).rounded(.up))
            for k in 1..<max(1, count) {
                guard let cut = job.cutPoint(near: Double(k) * seconds, after: cuts.last ?? .zero) else { continue }
                cuts.append(cut)
            }
            let bounds = [CMTime.zero] + cuts + [duration]
            let n = bounds.count - 1
            var urls: [URL] = []
            do {
                for i in 0..<n {
                    let url = partURL(i, n)
                    try await job.export(CMTimeRange(start: bounds[i], end: bounds[i + 1]), to: url, title: nil)
                    urls.append(url)
                }
            } catch {
                urls.forEach { try? FileManager.default.removeItem(at: $0) }
                throw error
            }
            return urls

        case .ranges(let ranges):
            guard !ranges.isEmpty else { throw TranscodeError.invalidSettings("no ranges to split") }
            var urls: [URL] = []
            do {
                for (i, r) in ranges.enumerated() {
                    let end = r.end >= duration.seconds ? duration : min(duration, CMTime(seconds: r.end, preferredTimescale: 600_000))
                    let start = job.keyframe(atOrBefore: CMTime(seconds: max(0, r.start), preferredTimescale: 600_000))
                    guard end > start else { throw TranscodeError.invalidSettings("the range \(r.start)–\(r.end) s is empty") }
                    let url = partURL(i, ranges.count)
                    try await job.export(CMTimeRange(start: start, end: end), to: url, title: r.title)
                    urls.append(url)
                }
            } catch {
                urls.forEach { try? FileManager.default.removeItem(at: $0) }
                throw error
            }
            return urls

        case .maxBytes(let limit):
            guard limit > 0 else { throw TranscodeError.invalidSettings("a part size of \(limit) bytes") }
            return try await splitBySize(job, source: source, limit: limit, partURL: partURL)
        }
    }

    /// Cuts from measured bitrate (with margin), then checks every written part and re-cuts it shorter when it's
    /// over the limit. Parts go to hidden temporary files first, since their number is only known at the end.
    private static func splitBySize(_ job: Job, source: URL, limit: Int64, partURL: (Int, Int) -> URL) async throws -> [URL] {
        let total = Double(fileSize(source))
        let seconds = job.duration.seconds
        var budget = total > 0 ? seconds * Double(limit) / total * 0.92 : seconds
        let folder = partURL(0, 1).deletingLastPathComponent()
        let tag = UUID().uuidString.prefix(8)
        let ext = [AVFileType.mp4: "mp4", .m4v: "m4v", .m4a: "m4a"][job.fileType] ?? "mov"
        var temps: [URL] = []
        var start = CMTime.zero
        do {
            while start < job.duration {
                var end = job.endCut(from: start, target: start.seconds + budget)
                var attempt = 0
                while true {
                    let temp = folder.appendingPathComponent(".\(tag)-\(temps.count).transcode-partial.\(ext)")
                    try await job.export(CMTimeRange(start: start, end: end), to: temp, title: nil)
                    let size = fileSize(temp)
                    if size <= limit {
                        temps.append(temp)
                        break
                    }
                    try? FileManager.default.removeItem(at: temp)
                    attempt += 1
                    let length = (end - start).seconds
                    let shorter = start.seconds + length * Double(limit) / Double(size) * 0.95
                    let next = job.endCut(from: start, target: shorter)
                    guard attempt < 12, next < end, (next - start).seconds > 0.01 else {
                        let mb = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                        let max = ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
                        throw TranscodeError.targetTooSmall(
                            "Parts can't be kept under \(max): the stretch from \(clock(start.seconds)) to \(clock(end.seconds)) alone takes \(mb), and it can't be cut shorter without re-encoding.")
                    }
                    end = next
                    budget = min(budget, (end - start).seconds)
                }
                start = end
            }
        } catch {
            temps.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
        var urls: [URL] = []
        for (i, temp) in temps.enumerated() {
            let url = partURL(i, temps.count)
            try? FileManager.default.removeItem(at: url)
            do { try FileManager.default.moveItem(at: temp, to: url) } catch {
                temps[i...].forEach { try? FileManager.default.removeItem(at: $0) }
                throw TranscodeError.writerFailed(error.localizedDescription)
            }
            urls.append(url)
        }
        return urls
    }

    static func clock(_ s: Double) -> String { ContactSheet.clock(s) }

    /// Movie times of the video track's sync samples, sorted.
    static func syncTimes(_ track: AVAssetTrack, in asset: AVAsset, duration: CMTime) async throws -> [CMTime] {
        var offset = CMTime.zero
        if let s = try await track.load(.segments).first(where: { !$0.isEmpty }) {
            offset = s.timeMapping.target.start - s.timeMapping.source.start
        }
        var times: [CMTime] = []
        if try await track.load(.canProvideSampleCursors), let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() {
            repeat {
                if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue { times.append(cursor.presentationTimeStamp + offset) }
            } while cursor.stepInDecodeOrder(byCount: 1) == 1
        } else {
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            reader.add(out)
            reader.startReading()
            while let sb = out.copyNextSampleBuffer() {
                guard CMSampleBufferGetNumSamples(sb) > 0 else { continue }
                let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
                if a?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                    times.append(CMSampleBufferGetPresentationTimeStamp(sb) + offset)
                }
            }
        }
        let valid = times.filter { $0 >= .zero && $0 < duration }.sorted()
        return valid.isEmpty ? [.zero] : valid
    }

    private static func outputType(_ source: URL, asset: AVAsset, hasVideo: Bool) async throws -> AVFileType {
        let preferred: AVFileType = switch source.pathExtension.lowercased() {
        case "mp4": .mp4
        case "m4v": .m4v
        case "m4a", "m4b": .m4a
        default: hasVideo ? .mov : .m4a
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw TranscodeError.readerFailed("this file can't be copied without re-encoding")
        }
        let supported = await session.compatibleFileTypes
        if supported.contains(preferred) { return preferred }
        if let fallback = [AVFileType.mov, .mp4, .m4a].first(where: supported.contains) { return fallback }
        throw TranscodeError.invalidSettings("this file can't be split without re-encoding")
    }

    private struct Job: @unchecked Sendable {
        let asset: AVURLAsset
        let duration: CMTime
        /// nil for audio-only files (cut anywhere).
        let keyframes: [CMTime]?
        let fileType: AVFileType
        let metadata: [AVMetadataItem]
        let control: JobControl?

        func keyframe(atOrBefore t: CMTime) -> CMTime {
            guard let k = keyframes else { return t }
            return k.last { $0 <= t } ?? .zero
        }

        /// The cut closest to `seconds`, strictly between `after` and the end.
        func cutPoint(near seconds: Double, after: CMTime) -> CMTime? {
            let target = CMTime(seconds: seconds, preferredTimescale: 600_000)
            guard let k = keyframes else { return target > after && target < duration ? target : nil }
            let candidates = k.filter { $0 > after && $0 < duration }
            return candidates.min { abs(($0 - target).seconds) < abs(($1 - target).seconds) }
        }

        /// End of a part starting at `start` aimed at `target`: the last keyframe at or before it (at least one
        /// keyframe on), or the end of the file.
        func endCut(from start: CMTime, target: Double) -> CMTime {
            if target >= duration.seconds { return duration }
            let t = CMTime(seconds: target, preferredTimescale: 600_000)
            guard let k = keyframes else { return max(t, start + CMTime(value: 1, timescale: 1000)) }
            if let before = k.last(where: { $0 <= t && $0 > start }) { return before }
            return k.first { $0 > start } ?? duration
        }

        func export(_ range: CMTimeRange, to url: URL, title: String?) async throws {
            try control?.checkpoint()
            try? FileManager.default.removeItem(at: url)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw TranscodeError.writerFailed("couldn't start a passthrough export")
            }
            session.timeRange = range
            session.shouldOptimizeForNetworkUse = false
            if let title {
                let item = AVMutableMetadataItem()
                item.identifier = .commonIdentifierTitle
                item.value = title as NSString
                item.extendedLanguageTag = "und"
                session.metadata = metadata.filter { $0.commonKey != .commonKeyTitle } + [item]
            }
            let control = control, fileType = fileType
            let box = SessionBox(session: session)
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await box.session.export(to: url, as: fileType) }
                    if let control {
                        group.addTask {
                            while !control.isCancelled { try await Task.sleep(nanoseconds: 200_000_000) }
                            throw TranscodeError.cancelled
                        }
                    }
                    try await group.next()
                    group.cancelAll()
                }
            } catch {
                try? FileManager.default.removeItem(at: url)
                if error is CancellationError || (error as? TranscodeError) == .cancelled { throw TranscodeError.cancelled }
                throw TranscodeError.writerFailed(error.localizedDescription)
            }
        }
    }
}

private final class SessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(session: AVAssetExportSession) { self.session = session }
}
