import AVFoundation
import CoreMedia
import Foundation

/// A job's timeline edits, resolved against the source: which parts of the source are kept, how fast they play,
/// how far the audio is shifted, and the fades. Times are seconds.
public struct EditPlan: Sendable, Hashable {
    /// Source-time spans kept, in order and non-overlapping.
    public var keep: [TimeSpan]
    public var speed: Double
    /// Positive = audio plays later than the picture.
    public var audioOffset: Double
    public var fadeIn: Double
    public var fadeOut: Double
    public var dropAudio: Bool
    /// Fill slow motion with interpolated frames (when the Mac supports it).
    public var interpolateSlowMotion: Bool

    /// Length of the output.
    public var outputDuration: Double { keep.reduce(0) { $0 + $1.duration } / speed }

    /// Cuts, speed or an audio shift need a rebuilt timeline (an AVComposition). A single kept span with nothing
    /// else is an ordinary trim, which the reader handles directly.
    public var usesComposition: Bool { keep.count > 1 || abs(speed - 1) > 0.001 || abs(audioOffset) > 0.0005 }

    public var hasFades: Bool { fadeIn > 0 || fadeOut > 0 }

    /// Builds the plan from settings and per-job overrides; nil when nothing changes the timeline.
    public static func resolve(settings e: EditSettings, trimStart: Double?, trimEnd: Double?, removed: [TimeSpan]?,
                               audioOffset: Double?, duration: Double) -> EditPlan? {
        guard duration > 0 else { return nil }
        let start = max(0, min(duration, trimStart ?? 0))
        let end = max(start, min(duration, trimEnd ?? duration))
        var keep = [TimeSpan(start: start, end: end)]
        let cuts = (removed ?? []).map { TimeSpan(start: max(0, min($0.start, $0.end)), end: min(duration, max($0.start, $0.end))) }
            .filter { $0.duration > 0.01 }
            .sorted { $0.start < $1.start }
        for cut in cuts {
            keep = keep.flatMap { k -> [TimeSpan] in
                guard cut.end > k.start, cut.start < k.end else { return [k] }
                var parts: [TimeSpan] = []
                if cut.start > k.start { parts.append(TimeSpan(start: k.start, end: cut.start)) }
                if cut.end < k.end { parts.append(TimeSpan(start: cut.end, end: k.end)) }
                return parts
            }
        }
        keep.removeAll { $0.duration < 0.05 }
        guard !keep.isEmpty else { return nil }
        let speed = min(16, max(0.25, e.speed))
        let plan = EditPlan(keep: keep, speed: speed, audioOffset: max(-5, min(5, audioOffset ?? 0)),
                            fadeIn: max(0, e.fadeIn), fadeOut: max(0, e.fadeOut), dropAudio: e.dropsAudio,
                            interpolateSlowMotion: e.smoothSlowMotion && speed < 1)
        guard plan.usesComposition || plan.hasFades || !cuts.isEmpty else { return nil }
        return plan
    }

    /// Output time of a source time. Times inside a cut land on the start of the next kept span; nil past the end.
    public func outputTime(_ t: Double) -> Double? {
        var elapsed = 0.0
        for k in keep {
            if t < k.start { return elapsed / speed }
            if t <= k.end { return (elapsed + t - k.start) / speed }
            elapsed += k.duration
        }
        return nil
    }

    /// Re-times source chapters onto the output timeline, merging chapters whose content was cut away.
    public func map(chapters: [ChapterInfo]) -> [ChapterInfo] {
        var out: [ChapterInfo] = []
        let total = outputDuration
        for c in chapters {
            guard let s = outputTime(c.start) ?? (c.start < (keep.first?.start ?? 0) ? 0 : nil), s < total - 0.05 else { continue }
            if let last = out.last, abs(last.start - s) < 0.05 { out[out.count - 1].title = c.title; continue }
            out.append(ChapterInfo(title: c.title, start: s, duration: 0))
        }
        for i in out.indices { out[i].duration = (i + 1 < out.count ? out[i + 1].start : total) - out[i].start }
        return out
    }

    /// Re-times subtitle cues; parts of cues inside cuts are dropped.
    public func map(cues: [SubtitleCue]) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        var elapsed = 0.0
        for k in keep {
            for c in cues where c.end > k.start && c.start < k.end {
                let s = (elapsed + max(c.start, k.start) - k.start) / speed
                let e = (elapsed + min(c.end, k.end) - k.start) / speed
                if e - s > 0.05 { out.append(SubtitleCue(start: s, end: e, text: c.text)) }
            }
            elapsed += k.duration
        }
        return out
    }

    /// Video/fade multiplier (0…1) at an output time.
    public func fadeGain(at t: Double) -> Double {
        var g = 1.0
        if fadeIn > 0 { g = min(g, max(0, t / fadeIn)) }
        if fadeOut > 0 { g = min(g, max(0, (outputDuration - t) / fadeOut)) }
        return g
    }
}

/// Builds the edited timeline as an AVMutableComposition. Track IDs are preserved so the rest of the pipeline
/// (which refers to source track IDs) works unchanged.
enum EditComposition {
    static func build(source: AVAsset, plan: EditPlan, videoTrackID: Int32?, audioTrackIDs: [Int32],
                      textTrackIDs: [Int32]) async throws -> AVMutableComposition {
        let comp = AVMutableComposition()
        let duration = try await source.load(.duration)
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 90_000) }

        func add(_ id: Int32, offset: Double) async throws {
            guard let src = try await source.loadTrack(withTrackID: id) else { return }
            let type = src.mediaType
            guard let track = comp.addMutableTrack(withMediaType: type, preferredTrackID: id)
                ?? comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { return }
            if type == .video { track.preferredTransform = try await src.load(.preferredTransform) }
            track.languageCode = try await src.load(.languageCode)
            let srcRange = try await src.load(.timeRange)
            var cursor = CMTime.zero
            for k in plan.keep {
                // Audio moved later reads earlier source audio for the same picture, and vice versa.
                let wantStart = time(k.start - offset)
                let wantEnd = time(k.end - offset)
                let lo = max(wantStart, srcRange.start)
                let hi = min(wantEnd, min(srcRange.end, duration))
                let length = time(k.duration)
                if lo > wantStart { track.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: min(length, lo - wantStart))) }
                if hi > lo {
                    try track.insertTimeRange(CMTimeRange(start: lo, end: hi), of: src, at: cursor + max(.zero, lo - wantStart))
                    if hi < wantEnd { track.insertEmptyTimeRange(CMTimeRange(start: cursor + (hi - wantStart), duration: wantEnd - hi)) }
                } else if lo <= wantStart {
                    track.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: length))
                }
                cursor = cursor + length
            }
        }

        if let v = videoTrackID { try await add(v, offset: 0) }
        for a in audioTrackIDs { try await add(a, offset: plan.audioOffset) }
        for t in textTrackIDs { try await add(t, offset: 0) }

        let total = time(plan.keep.reduce(0) { $0 + $1.duration })
        if abs(plan.speed - 1) > 0.001 {
            comp.scaleTimeRange(CMTimeRange(start: .zero, duration: total),
                                toDuration: CMTime(seconds: total.seconds / plan.speed, preferredTimescale: 90_000))
        }
        return comp
    }
}
