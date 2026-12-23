import SwiftUI
import TranscodeCore

/// Plain-language description of a preset's settings.
enum PresetDescription {
    static func rows(_ s: EncodeSettings) -> [(String, String)] {
        var rows: [(String, String)] = []
        switch s.kind {
        case .video:
            rows.append((String(localized: "Format"), s.container.displayName))
            if s.video.mode == .copy {
                rows.append((String(localized: "Video"), String(localized: "Copied as-is (no re-encode)")))
            } else if s.video.mode == .remove {
                rows.append((String(localized: "Video"), String(localized: "Removed")))
            } else {
                rows.append((String(localized: "Video"), s.video.codec.displayName))
                if let t = s.targetSize {
                    rows.append((String(localized: "Size"), String(localized: "Under \(formatBytes(t.bytes))")))
                } else if s.sourceBitrateFactor > 0 {
                    rows.append((String(localized: "Bitrate"), String(localized: "\(Int(s.sourceBitrateFactor * 100))% of the source")))
                } else if s.video.codec.supportsBitrateControl {
                    switch s.video.rate.mode {
                    case .quality: rows.append((String(localized: "Quality"), "\(Int(s.video.rate.quality * 100))%"))
                    case .averageBitrate, .constantBitrate: rows.append((String(localized: "Bitrate"), "\(s.video.rate.bitrateKbps) kb/s"))
                    }
                }
                rows.append((String(localized: "Resolution"), resolution(s.video.resolution)))
                rows.append((String(localized: "Frame rate"), frameRate(s.video.frameRate)))
                rows.append((String(localized: "HDR"), s.video.hdr == .preserve ? String(localized: "Kept when the format allows") : String(localized: "Tone-mapped to SDR")))
            }
            rows.append((String(localized: "Audio"), audio(s.audio)))
        case .audio:
            rows.append((String(localized: "Format"), s.container.displayName))
            rows.append((String(localized: "Audio"), audio(s.audio)))
        case .image, .frame, .imageSequence:
            rows.append((String(localized: "Format"), s.image.format.displayName))
            if [.heic, .jpeg, .avif, .webp, .jpeg2000].contains(s.image.format) {
                rows.append((String(localized: "Quality"), "\(Int(s.image.quality * 100))%"))
            }
            rows.append((String(localized: "Size"), s.image.maxPixelSize.map { String(localized: "Longest side \($0) px") } ?? String(localized: "Original")))
            if s.image.stripMetadata { rows.append((String(localized: "Metadata"), String(localized: "Removed"))) }
        case .animation:
            rows.append((String(localized: "Format"), s.animation.format.displayName))
            rows.append((String(localized: "Frame rate"), "\(Int(s.animation.fps)) fps"))
            rows.append((String(localized: "Width"), "\(s.animation.maxWidth) px"))
        case .pdf:
            rows.append((String(localized: "Format"), "PDF, one image per page"))
        case .contactSheet:
            rows.append((String(localized: "Format"), s.contactSheet.format.displayName))
            rows.append((String(localized: "Grid"), "\(s.contactSheet.columns) × \(s.contactSheet.rows)"))
            rows.append((String(localized: "Width"), "\(s.contactSheet.width) px"))
        }
        if s.kind == .video || s.kind == .audio {
            if s.edit.speed != 1 { rows.append((String(localized: "Speed"), "\(s.edit.speed.formatted())×")) }
            if s.split.mode != .off { rows.append((String(localized: "Split"), String(localized: "Into parts"))) }
        }
        return rows
    }

    static func resolution(_ r: ResolutionRule) -> String {
        switch r.mode {
        case .source: String(localized: "Same as source")
        case .fit: String(localized: "Up to \(min(r.width, r.height))p")
        case .exact: "\(r.width) × \(r.height)"
        case .scale: "\(Int(r.factor * 100))%"
        }
    }

    static func frameRate(_ f: FrameRateRule) -> String {
        switch f.mode {
        case .source: String(localized: "Same as source")
        case .peak: String(localized: "Up to \(Int(f.fps)) fps")
        case .constant: String(localized: "\(f.fps.formatted()) fps constant")
        }
    }

    static func audio(_ a: AudioSettings) -> String {
        switch a.mode {
        case .remove: return String(localized: "Removed")
        case .copy: return String(localized: "Copied as-is")
        case .encode:
            var text = a.codec.usesBitrate ? "\(a.codec.displayName) \(a.bitrateKbps) kb/s" : a.codec.displayName
            if a.mixdown != .source { text += " · \(a.mixdown.displayName)" }
            if a.passthroughWhenCompatible { text += String(localized: " (copied when already compatible)") }
            return text
        }
    }
}
