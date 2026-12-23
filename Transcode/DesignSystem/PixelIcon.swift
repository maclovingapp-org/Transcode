import SwiftUI
import TranscodeCore

/// A Pixelarticons icon (MIT, bundled in Assets.xcassets/PixelIcons as `px-<name>`), drawn in the current
/// text colour. The icons sit on a 24-unit grid, so they stay crisp at 12 or 24 pt; use those sizes.
struct PixelIcon: View {
    let name: String
    var size: CGFloat = 24

    init(_ name: String, size: CGFloat = 24) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image("px-\(name)")
            .renderingMode(.template)
            .resizable()
            .interpolation(.none)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Which pixel icon stands for what.
enum PixelIcons {
    static func group(_ g: PresetGroup) -> String {
        switch g {
        case .recommended: "star"
        case .appleDevices: "laptop"
        case .webSocial: "globe"
        case .professional: "sliders"
        case .audio: "music"
        case .images: "image"
        case .myPresets: "bookmark"
        }
    }

    static func preset(_ p: Preset) -> String {
        if let icon = byID[p.id] { return icon }
        switch p.settings.kind {
        case .audio: return "music"
        case .image, .frame: return "image"
        case .animation: return "images"
        case .imageSequence: return "grid-3x3"
        case .pdf: return "file-text"
        default: return "video"
        }
    }

    static func kind(_ k: MediaKind) -> String {
        switch k {
        case .video: "video"
        case .audio: "music"
        case .image: "image"
        case .unsupported: "square-alert"
        }
    }

    static func saveRule(_ r: OutputRule) -> String {
        switch r {
        case .sameFolder: "folder"
        case .fixedFolder: "inbox"
        case .ask: "circle-question"
        case .replaceOriginal: "reload"
        }
    }

    /// The pixel icon for a place that used to name an SF Symbol. Transcode draws no SF Symbols in its own UI.
    static func symbol(_ sf: String) -> String {
        switch sf {
        case "film", "film.stack": "video"
        case "cpu": "cpu"
        case "waveform": "audio-waveform"
        case "photo": "image"
        case "photo.stack", "sparkles.rectangle.stack": "images"
        case "nosign", "xmark.circle.fill": "cancel"
        case "info.circle": "circle-info"
        case "scissors": "scissors"
        case "wand.and.stars": "magic-edit"
        case "crop.rotate": "crop"
        case "signature": "pencil"
        case "captions.bubble": "message-text"
        case "doc.text": "file-text"
        case "list.number": "bulletlist"
        case "tag": "label"
        case "shippingbox": "box"
        case "square.and.arrow.down", "arrow.down.document": "download"
        case "checkmark.circle", "checkmark.circle.fill": "check"
        case "bolt.fill": "zap"
        case "minus.circle": "cancel"
        case "trash": "trash"
        default: "file-text"
        }
    }

    private static let byID: [String: String] = [
        "smart-hevc": "sparkles", "smart-h264": "check", "same-smaller": "arrow-down-box", "web-share": "share",
        "under-25": "mail", "under-60": "send", "audio-aac-256": "music", "audio-alac": "waves",
        "iphone": "smartphone", "ipad": "tablet", "appletv-4k": "tv", "apple-watch": "watch", "mac-prores": "laptop",
        "vision-pro": "sunglasses",
        "timelapse-8x": "speed-fast", "slow-motion": "speed-slow", "youtube-1080": "play", "youtube-4k": "play",
        "instagram-reel": "camera", "tiktok": "video", "x-twitter": "message", "linkedin": "briefcase",
        "discord-10": "message-text", "slack": "message-reply", "whatsapp": "phone", "email-25": "mail",
        "hevc-422-10": "video", "h264-intra": "frame", "av1": "cpu", "fast-draft": "zap", "remux-mp4": "box",
        "remux-mov": "box", "mkv-hevc": "archive", "strip-audio": "volume-x", "seq-png": "grid-3x3",
        "seq-tiff": "grid-3x3", "seq-heic": "grid-3x3", "seq-jpeg": "grid-3x3", "gif": "images", "apng": "images",
        "heics": "images", "contact-sheet": "grid-2x3", "frame-png": "crop",
        "aac-128": "music", "aac-192": "music", "aac-256": "music", "aac-320": "music", "he-aac": "music",
        "alac": "waves", "wav-16": "audio-waveform", "wav-24": "audio-waveform", "aiff": "audio-waveform",
        "caf-opus": "headphone", "caf-flac": "waves", "audiobook": "book-open",
        "heic": "image", "jpeg": "image", "png": "image", "tiff": "image", "webp": "globe", "avif": "globe",
        "gif-still": "image", "pdf": "file-text", "jpeg-web-2048": "globe", "live-still": "camera"
    ]
}
