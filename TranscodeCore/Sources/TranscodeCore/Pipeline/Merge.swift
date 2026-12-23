import AVFoundation
import CoreMedia
import Foundation

/// Concatenates several sources into one composition.
enum MergeBuilder {
    struct Result: @unchecked Sendable {
        var composition: AVMutableComposition
        var videoComposition: AVVideoComposition?
        var info: MediaInfo
        /// Codec, dimensions, transform and frame rate all match: prefer lossless stream copy.
        var streamCopyPossible: Bool
    }

    static func build(sources: [URL], infos: [MediaInfo]) async throws -> Result {
        let comp = AVMutableComposition()
        let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var segments: [(CMTimeRange, VideoTrackInfo)] = []
        var anyAudio = false
        var chapters: [ChapterInfo] = []

        for (url, info) in zip(sources, infos) {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await asset.load(.duration)
            let range = CMTimeRange(start: .zero, duration: duration)
            if let v = try await asset.loadTracks(withMediaType: .video).first, let vi = info.primaryVideo {
                let vr = try await v.load(.timeRange)
                try vTrack?.insertTimeRange(CMTimeRange(start: vr.start, duration: min(vr.duration, duration)), of: v, at: cursor)
                segments.append((CMTimeRange(start: cursor, duration: duration), vi))
            }
            if let a = try await asset.loadTracks(withMediaType: .audio).first {
                let ar = try await a.load(.timeRange)
                try aTrack?.insertTimeRange(CMTimeRange(start: ar.start, duration: min(ar.duration, duration)), of: a, at: cursor)
                anyAudio = true
            }
            // Each file keeps its chapters; a file without any becomes one chapter named after it.
            if info.chapters.isEmpty {
                chapters.append(ChapterInfo(title: url.deletingPathExtension().lastPathComponent, start: cursor.seconds, duration: duration.seconds))
            } else {
                chapters += info.chapters.map { ChapterInfo(title: $0.title, start: cursor.seconds + $0.start, duration: $0.duration) }
            }
            cursor = cursor + range.duration
        }
        if !anyAudio, let aTrack { comp.removeTrack(aTrack) }

        let first = infos.first(where: { $0.primaryVideo != nil })?.primaryVideo
        let allMatch = segments.allSatisfy { seg in
            guard let f = first else { return false }
            let v = seg.1
            return v.codecFourCC == f.codecFourCC && v.encodedWidth == f.encodedWidth && v.encodedHeight == f.encodedHeight
                && v.transform == f.transform && abs(v.nominalFrameRate - f.nominalFrameRate) < 0.5 && v.bitDepth == f.bitDepth
        }

        var videoComposition: AVVideoComposition?
        var renderW = first?.displayWidth ?? 1920, renderH = first?.displayHeight ?? 1080
        if let vTrack, !segments.isEmpty {
            // Always render through a composition when re-encoding so mixed sizes/orientations are fitted.
            renderW = segments.map(\.1.displayWidth).max() ?? renderW
            renderH = segments.first(where: { $0.1.displayWidth == renderW })?.1.displayHeight ?? renderH
            let maxFPS = segments.map(\.1.nominalFrameRate).max() ?? 30
            var instructions: [AVVideoCompositionInstruction] = []
            for (range, v) in segments {
                var layer = AVVideoCompositionLayerInstruction.Configuration(trackID: vTrack.trackID)
                layer.setTransform(fitTransform(v, renderW: renderW, renderH: renderH), at: range.start)
                let inst = AVVideoCompositionInstruction(configuration: .init(
                    backgroundColor: CGColor(gray: 0, alpha: 1),
                    layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
                    timeRange: range))
                instructions.append(inst)
            }
            let config = AVVideoComposition.Configuration(
                colorPrimaries: first?.colorPrimaries, colorTransferFunction: first?.transferFunction,
                colorYCbCrMatrix: first?.yCbCrMatrix,
                frameDuration: CMTime(value: 1, timescale: CMTimeScale(max(1, maxFPS.rounded()))),
                instructions: instructions, renderSize: CGSize(width: renderW, height: renderH))
            videoComposition = AVVideoComposition(configuration: config)
        }

        var info = infos.first ?? MediaInfo.placeholder(url: sources[0], kind: .video)
        info.duration = cursor.seconds
        info.chapters = chapters
        info.subtitles = []
        info.fileSize = infos.reduce(0) { $0 + $1.fileSize }
        if var v = first, let vTrack {
            v.trackID = vTrack.trackID
            if !allMatch {
                // The composition renders upright at renderSize.
                v.encodedWidth = renderW
                v.encodedHeight = renderH
                v.displayWidth = renderW
                v.displayHeight = renderH
                v.rotation = 0
                v.transform = [1, 0, 0, 1, 0, 0]
                v.pixelAspectRatio = 1
            }
            info.video = [v]
        }
        if anyAudio, let aTrack, var a = infos.first(where: { !$0.audio.isEmpty })?.audio.first {
            a.trackID = aTrack.trackID
            info.audio = [a]
        } else {
            info.audio = []
        }
        return Result(composition: comp, videoComposition: allMatch ? nil : videoComposition, info: info, streamCopyPossible: allMatch)
    }

    /// Transform that applies the source orientation and fits it centred inside the render size.
    static func fitTransform(_ v: VideoTrackInfo, renderW: Int, renderH: Int) -> CGAffineTransform {
        let t = v.affineTransform
        let rect = CGRect(x: 0, y: 0, width: v.encodedWidth, height: v.encodedHeight).applying(t)
        let s = min(CGFloat(renderW) / rect.width, CGFloat(renderH) / rect.height)
        let w = rect.width * s, h = rect.height * s
        return t.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: (CGFloat(renderW) - w) / 2, y: (CGFloat(renderH) - h) / 2))
    }
}
