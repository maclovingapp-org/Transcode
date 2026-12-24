import CoreGraphics
import Foundation
import Observation
import TranscodeCore

/// One card in the queue.
@Observable
final class JobItem: Identifiable {
    enum Status: String, Codable, Equatable {
        case ready, queued, analyzing, running, paused, finalizing, waitingForFolder, done, failed, cancelled

        var isActive: Bool { [.analyzing, .running, .finalizing, .paused].contains(self) }
        var isFinished: Bool { [.done, .failed, .cancelled].contains(self) }
        var canConvert: Bool { [.ready, .failed, .cancelled, .done].contains(self) }
    }

    let id: JobID
    var sources: [URL]
    var sidecars: [URL]
    var bookmarks: [Data]
    var kind: MediaKind
    var info: MediaInfo?
    var thumbnail: CGImage?
    var isAnalyzing = true
    /// 0…1 while an MKV/WebM is being rewrapped so macOS can read it; nil otherwise.
    var prepareProgress: Double?
    /// nil = follows the toolbar's preset.
    var presetID: String?
    /// Full per-job settings once the user edits anything in the inspector.
    var customSettings: EncodeSettings?
    var overrides = JobOverrides()
    var status: Status = .ready
    var progress: JobProgress?
    var result: JobResult?
    var failure: TranscodeFailure?
    var planSummary: String?
    var addedAt = Date()
    var displayNameOverride: String?

    init(id: JobID = JobID(), sources: [URL], sidecars: [URL] = [], kind: MediaKind) {
        self.id = id
        self.sources = sources
        self.sidecars = sidecars
        self.kind = kind
        bookmarks = sources.compactMap(FolderAccess.fileBookmark)
    }

    var primaryURL: URL { sources[0] }

    var displayName: String {
        if let d = displayNameOverride { return d }
        return sources.count > 1 ? "\(sources.count) files" : primaryURL.lastPathComponent
    }

    var isUnsupported: Bool { kind == .unsupported || info?.kind == .unsupported }

    var fractionComplete: Double {
        switch status {
        case .done: 1
        case .running, .paused, .finalizing: progress?.fraction ?? 0
        default: 0
        }
    }

    var badges: [String] {
        guard let info else { return [] }
        var b: [String] = []
        if let v = info.primaryVideo {
            b.append(v.codec?.shortName ?? v.codecFourCC.uppercased())
            let short = min(v.displayWidth, v.displayHeight)
            b.append(short >= 2160 ? "4K" : "\(short)p")
            switch v.hdr {
            case .sdr: break
            case .hdr10: b.append("HDR10")
            case .hlg: b.append("HLG")
            case .dolbyVision: b.append("DV")
            }
        } else if let a = info.audio.first {
            b.append(a.codecName)
            b.append(a.channels == 6 ? "5.1" : (a.channels == 1 ? "Mono" : "Stereo"))
        } else if let i = info.image {
            b.append((i.typeIdentifier.split(separator: ".").last.map(String.init) ?? "Image").uppercased())
            b.append("\(i.width)×\(i.height)")
        }
        return b
    }
}

/// Codable snapshot for queue persistence.
struct JobItemSnapshot: Codable {
    var id: JobID
    var bookmarks: [Data]
    var paths: [String]
    var sidecarPaths: [String]
    var kind: MediaKind
    var presetID: String?
    var customSettings: EncodeSettings?
    var overrides: JobOverrides
    var status: JobItem.Status
    var result: JobResult?
    var failure: TranscodeFailure?
    var addedAt: Date
    var displayNameOverride: String?

    init(_ item: JobItem) {
        id = item.id
        bookmarks = item.bookmarks
        paths = item.sources.map(\.path)
        sidecarPaths = item.sidecars.map(\.path)
        kind = item.kind
        presetID = item.presetID
        customSettings = item.customSettings
        overrides = item.overrides
        status = item.status
        result = item.result
        failure = item.failure
        addedAt = item.addedAt
        displayNameOverride = item.displayNameOverride
    }

    func makeItem() -> JobItem {
        var urls: [URL] = []
        for (i, path) in paths.enumerated() {
            if i < bookmarks.count, let u = FolderAccess.resolveFileBookmark(bookmarks[i]) { urls.append(u) } else { urls.append(URL(fileURLWithPath: path)) }
        }
        let item = JobItem(id: id, sources: urls, sidecars: sidecarPaths.map { URL(fileURLWithPath: $0) }, kind: kind)
        item.bookmarks = bookmarks
        item.presetID = presetID
        item.customSettings = customSettings
        item.overrides = overrides
        item.result = result
        item.failure = failure
        item.addedAt = addedAt
        item.displayNameOverride = displayNameOverride
        switch status {
        case .done, .failed, .cancelled, .ready: item.status = status
        default: item.status = .queued // in-flight at quit: restart cleanly
        }
        return item
    }
}

/// One saved entry, or nil when it can't be read: a damaged entry mustn't empty the whole list.
struct ReadableSnapshot: Decodable {
    var value: JobItemSnapshot?
    init(from decoder: Decoder) throws { value = try? JobItemSnapshot(from: decoder) }
}
