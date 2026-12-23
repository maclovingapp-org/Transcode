import Foundation

/// Canonical definitions of the shipped presets. `transcodectl export-presets` writes these to the
/// app bundle's `Presets/*.json`; a unit test checks the bundled JSON matches.
public enum BuiltInPresets {
    public static var all: [Preset] {
        recommended + appleDevices + webSocial + professional + audio + images
    }

    public static let defaultPresetID = "smart-hevc"

    static func video(_ codec: VideoCodec, quality: Double = 0.65, container: ContainerFormat = .mp4,
                      audio: AudioSettings = AudioSettings(codec: .aac, bitrateKbps: 192, mixdown: .source)) -> EncodeSettings {
        var s = EncodeSettings(kind: .video, container: container)
        s.video = VideoSettings(codec: codec, rate: .quality(quality))
        s.audio = audio
        s.audio.passthroughWhenCompatible = true
        return s
    }

    static func preset(_ id: String, _ name: String, _ group: PresetGroup, _ icon: String, _ summary: String,
                       requirements: [Preset.Requirement] = [], _ build: (inout EncodeSettings) -> Void) -> Preset {
        var s = EncodeSettings()
        build(&s)
        return Preset(id: id, name: name, group: group, icon: icon, summary: summary, settings: s, requirements: requirements)
    }

    // MARK: Recommended

    public static var recommended: [Preset] {
        [
            preset("smart-hevc", "Smart HEVC", .recommended, "sparkles",
                   "Visually lossless HEVC at the original size and frame rate; 10-bit when the source is HDR.") { s in
                s = video(.hevc, quality: 0.68)
                s.smartBitDepth = true
                s.video.bitDepth = .auto
            },
            preset("smart-h264", "Smart H.264 (compatible)", .recommended, "checkmark.seal",
                   "Plays everywhere. H.264 High at the original size, AAC audio.") { s in
                s = video(.h264, quality: 0.7)
                s.video.hdr = .toneMapSDR
            },
            preset("same-smaller", "Same as source, smaller", .recommended, "arrow.down.right.and.arrow.up.left",
                   "Keeps everything and halves the video bitrate.") { s in
                s = video(.hevc)
                s.sourceBitrateFactor = 0.5
                s.container = .mov
            },
            preset("web-share", "Web share", .recommended, "paperplane",
                   "1080p H.264 with AAC, fast-start for instant playback online.") { s in
                s = video(.h264, quality: 0.62)
                s.video.resolution = .fit(1920, 1080)
                s.video.frameRate = .peak(60)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 160, mixdown: .stereo)
            },
            preset("under-25", "Under 25 MB", .recommended, "envelope",
                   "Fits Discord and e-mail. Transcode picks size, frame rate and bitrate for you.") { s in
                s = video(.hevc)
                s.targetSize = .megabytes(25)
            },
            preset("under-60", "Under 60 MB", .recommended, "scalemass",
                   "A comfortable size for messaging apps and uploads.") { s in
                s = video(.hevc)
                s.targetSize = .megabytes(60)
            },
            preset("audio-aac-256", "Audio only (AAC 256k)", .recommended, "music.note",
                   "Extracts the soundtrack as high-quality AAC.") { s in
                s = EncodeSettings(kind: .audio, container: .m4a)
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 256)
                s.audio.tracks = .first
            },
            preset("audio-alac", "Audio only (Apple Lossless)", .recommended, "waveform.badge.plus",
                   "Extracts the soundtrack without losing a bit.") { s in
                s = EncodeSettings(kind: .audio, container: .m4a)
                s.audio = AudioSettings(codec: .alac)
                s.audio.tracks = .first
            },
        ]
    }

    // MARK: Apple devices

    public static var appleDevices: [Preset] {
        [
            preset("iphone", "iPhone", .appleDevices, "iphone", "HEVC up to 4K, keeps HDR, AAC stereo.") { s in
                s = video(.hevc, quality: 0.62, container: .mp4)
                s.video.resolution = .fit(3840, 2160)
                s.video.frameRate = .peak(60)
                s.audio.mixdown = .stereo
            },
            preset("ipad", "iPad", .appleDevices, "ipad", "HEVC up to 4K with surround audio kept.") { s in
                s = video(.hevc, quality: 0.64, container: .mp4)
                s.video.resolution = .fit(3840, 2160)
            },
            preset("appletv-4k", "Apple TV 4K", .appleDevices, "appletv", "HEVC 4K with HDR pass-through and 5.1 audio.") { s in
                s = video(.hevc, quality: 0.7, container: .m4v)
                s.video.resolution = .fit(3840, 2160)
                s.video.bitDepth = .auto
                s.audio.mixdown = .source
                s.audio.bitrateKbps = 384
            },
            preset("apple-watch", "Apple Watch", .appleDevices, "applewatch", "Small H.264 for watchOS: 480p, 30 fps.") { s in
                s = video(.h264, quality: 0.55, container: .mp4)
                s.video.resolution = .fit(640, 480)
                s.video.frameRate = .peak(30)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 96, mixdown: .stereo)
            },
            preset("mac-prores", "Mac (ProRes 422 for editing)", .appleDevices, "macbook", "Edit-friendly ProRes 422 in a MOV.") { s in
                s = video(.prores422, container: .mov, audio: AudioSettings(codec: .pcm24))
                s.audio.passthroughWhenCompatible = false
            },
            preset("vision-pro", "Apple Vision Pro", .appleDevices, "visionpro", "HEVC 4K at high quality; spatial video is kept when present.") { s in
                s = video(.hevc, quality: 0.78, container: .mov)
                s.video.resolution = .fit(3840, 2160)
                s.video.bitDepth = .auto
            },
        ]
    }

    // MARK: Web & social

    public static var webSocial: [Preset] {
        [
            preset("timelapse-8x", "Timelapse (8×)", .webSocial, "hare", "Plays 8× faster as 1080p HEVC. Timelapses don't keep the sound.") { s in
                s = video(.hevc, quality: 0.68)
                s.video.resolution = .fit(1920, 1080)
                s.edit.speed = 8
            },
            preset("slow-motion", "Slow motion (½×)", .webSocial, "tortoise", "Half speed with smooth in-between frames where this Mac supports it.") { s in
                s = video(.hevc, quality: 0.7)
                s.edit.speed = 0.5
                s.edit.smoothSlowMotion = true
            },
            preset("youtube-1080", "YouTube 1080p", .webSocial, "play.rectangle", "H.264 High at 1080p with AAC 384k.") { s in
                s = video(.h264, quality: 0.75)
                s.video.resolution = .fit(1920, 1080)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 320, mixdown: .stereo)
            },
            preset("youtube-4k", "YouTube 4K", .webSocial, "play.rectangle.fill", "HEVC 4K, HDR kept, for high-quality uploads.") { s in
                s = video(.hevc, quality: 0.78)
                s.video.resolution = .fit(3840, 2160)
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 320, mixdown: .stereo)
            },
            preset("instagram-reel", "Instagram Reel (9:16)", .webSocial, "camera", "1080×1920 portrait, cropped to fill.") { s in
                s = video(.h264, quality: 0.68)
                s.video.resolution = .exact(1080, 1920, fill: .crop)
                s.video.frameRate = .peak(30)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 128, mixdown: .stereo)
            },
            preset("tiktok", "TikTok", .webSocial, "music.note.tv", "1080×1920 portrait at up to 60 fps.") { s in
                s = video(.h264, quality: 0.68)
                s.video.resolution = .exact(1080, 1920, fill: .crop)
                s.video.frameRate = .peak(60)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 128, mixdown: .stereo)
            },
            preset("x-twitter", "X / Twitter", .webSocial, "bubble.left", "H.264 High, 1080p, 60 fps max, under 512 MB.") { s in
                s = video(.h264, quality: 0.62)
                s.video.profile = .h264High
                s.video.resolution = .fit(1920, 1080)
                s.video.frameRate = .peak(60)
                s.video.hdr = .toneMapSDR
                s.targetSize = TargetSize(bytes: 512_000_000, useWholeBudget: false)
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 128, mixdown: .stereo)
            },
            preset("linkedin", "LinkedIn", .webSocial, "briefcase", "1080p H.264, 30 fps, AAC.") { s in
                s = video(.h264, quality: 0.62)
                s.video.resolution = .fit(1920, 1080)
                s.video.frameRate = .peak(30)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 128, mixdown: .stereo)
            },
            preset("discord-10", "Discord (free, 10 MB)", .webSocial, "gamecontroller", "Squeezed under 10 MB for free Discord uploads.") { s in
                s = video(.h264)
                s.targetSize = .megabytes(10)
            },
            preset("slack", "Slack", .webSocial, "number", "1080p H.264 that previews inline.") { s in
                s = video(.h264, quality: 0.6)
                s.video.resolution = .fit(1920, 1080)
                s.video.hdr = .toneMapSDR
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 128, mixdown: .stereo)
            },
            preset("whatsapp", "WhatsApp (16 MB)", .webSocial, "message", "H.264 under 16 MB so it sends as video, not a document.") { s in
                s = video(.h264)
                s.targetSize = .megabytes(16)
            },
            preset("email-25", "Email (25 MB)", .webSocial, "envelope.badge", "Fits the usual 25 MB attachment limit.") { s in
                s = video(.h264)
                s.targetSize = .megabytes(25)
            },
        ]
    }

    // MARK: Professional

    public static var professional: [Preset] {
        let prores: [(String, String, VideoCodec)] = [
            ("prores-proxy", "ProRes 422 Proxy", .prores422Proxy), ("prores-lt", "ProRes 422 LT", .prores422LT),
            ("prores-422", "ProRes 422", .prores422), ("prores-hq", "ProRes 422 HQ", .prores422HQ),
            ("prores-4444", "ProRes 4444", .prores4444), ("prores-4444xq", "ProRes 4444 XQ", .prores4444XQ),
        ]
        var list = prores.map { id, name, codec in
            preset(id, name, .professional, "film", "\(name) in a MOV with 24-bit PCM audio.") { s in
                s = video(codec, container: .mov, audio: AudioSettings(codec: .pcm24))
                s.audio.passthroughWhenCompatible = false
            }
        }
        list += [
            preset("hevc-422-10", "HEVC 4:2:2 10-bit", .professional, "film.stack", "High-fidelity HEVC 4:2:2 for grading, where the hardware supports it.",
                   requirements: [.hevc422Encoder]) { s in
                s = video(.hevc, quality: 0.85, container: .mov, audio: AudioSettings(codec: .pcm24))
                s.video.chroma = .yuv422
                s.video.bitDepth = .ten
                s.video.profile = .hevcMain42210
            },
            preset("h264-intra", "H.264 All-Intra", .professional, "square.stack.3d.up", "Every frame a keyframe: fast scrubbing in editors.") { s in
                s = video(.h264, quality: 0.85, container: .mov, audio: AudioSettings(codec: .pcm16))
                s.video.allIntra = true
                s.video.hdr = .toneMapSDR
            },
            preset("av1", "AV1", .professional, "atom", "Hardware AV1 on Macs that have an AV1 encoder.", requirements: [.hardwareAV1Encoder]) { s in
                s = video(.av1, quality: 0.65)
            },
            preset("fast-draft", "Fast draft (HEVC)", .professional, "hare", "Speed first, for quick review copies.") { s in
                s = video(.hevc, quality: 0.5)
                s.video.prioritizeSpeed = true
                s.video.resolution = .fit(1920, 1080)
            },
            preset("remux-mp4", "Remux to MP4 (no re-encode)", .professional, "shippingbox", "Changes the container only. Instant and lossless.") { s in
                s = EncodeSettings(kind: .video, container: .mp4)
                s.video.mode = .copy
                s.audio.mode = .copy
            },
            preset("remux-mov", "Remux to MOV (no re-encode)", .professional, "shippingbox.fill", "Changes the container only. Instant and lossless.") { s in
                s = EncodeSettings(kind: .video, container: .mov)
                s.video.mode = .copy
                s.audio.mode = .copy
            },
            preset("mkv-hevc", "MKV (HEVC)", .professional, "shippingbox", "HEVC in Matroska, keeping every audio and subtitle track.") { s in
                s = video(.hevc, quality: 0.7, container: .mkv)
                s.audio.passthroughWhenCompatible = true
            },
            preset("strip-audio", "Remove audio", .professional, "speaker.slash", "Copies the video and drops every audio track.") { s in
                s = EncodeSettings(kind: .video, container: .mov)
                s.video.mode = .copy
                s.audio.mode = .remove
            },
            preset("seq-png", "Image sequence (PNG)", .professional, "photo.stack", "Every frame as a numbered PNG.") { s in
                s = EncodeSettings(kind: .imageSequence, container: .png)
                s.image = ImageSettings(format: .png)
            },
            preset("seq-tiff", "Image sequence (TIFF)", .professional, "photo.stack.fill", "Every frame as a numbered TIFF.") { s in
                s = EncodeSettings(kind: .imageSequence, container: .tiff)
                s.image = ImageSettings(format: .tiff)
            },
            preset("seq-heic", "Image sequence (HEIC)", .professional, "square.grid.3x3", "Every frame as a numbered HEIC, compact.") { s in
                s = EncodeSettings(kind: .imageSequence, container: .heic)
                s.image = ImageSettings(format: .heic, quality: 0.85)
            },
            preset("seq-jpeg", "Image sequence (JPEG)", .professional, "square.grid.3x3.fill", "Every frame as a numbered JPEG.") { s in
                s = EncodeSettings(kind: .imageSequence, container: .jpeg)
                s.image = ImageSettings(format: .jpeg, quality: 0.9)
            },
            preset("gif", "Animated GIF", .professional, "sparkles.rectangle.stack", "640 px wide, 12 fps, loops forever.") { s in
                s = EncodeSettings(kind: .animation, container: .gif)
                s.animation = AnimationSettings(format: .gif, fps: 12, maxWidth: 640)
            },
            preset("apng", "Animated PNG", .professional, "rectangle.stack", "Full-color animation with transparency support.") { s in
                s = EncodeSettings(kind: .animation, container: .png)
                s.animation = AnimationSettings(format: .png, fps: 15, maxWidth: 720)
            },
            preset("heics", "Animated HEIC", .professional, "rectangle.stack.fill", "Tiny, high-quality animation for Apple platforms.") { s in
                s = EncodeSettings(kind: .animation, container: .heics)
                s.animation = AnimationSettings(format: .heics, fps: 24, maxWidth: 1080)
            },
            preset("contact-sheet", "Contact sheet", .professional, "square.grid.4x3.fill", "A 4×4 grid of frames with timestamps and file details, as one JPEG.") { s in
                s = EncodeSettings(kind: .contactSheet, container: .jpeg)
            },
            preset("frame-png", "Extract frame (PNG)", .professional, "camera.viewfinder", "Saves the frame at the trim start (or the first frame).") { s in
                s = EncodeSettings(kind: .frame, container: .png)
                s.image = ImageSettings(format: .png)
            },
        ]
        return list
    }

    // MARK: Audio

    public static var audio: [Preset] {
        func a(_ id: String, _ name: String, _ icon: String, _ summary: String, _ codec: AudioCodec, _ kbps: Int = 256,
               _ container: ContainerFormat = .m4a, requirements: [Preset.Requirement] = []) -> Preset {
            preset(id, name, .audio, icon, summary, requirements: requirements) { s in
                s = EncodeSettings(kind: .audio, container: container)
                s.audio = AudioSettings(codec: codec, bitrateKbps: kbps)
                s.audio.tracks = .first
            }
        }
        return [
            a("aac-128", "AAC 128 kbps", "music.note", "Small and good for speech.", .aac, 128),
            a("aac-192", "AAC 192 kbps", "music.note", "Balanced quality for music.", .aac, 192),
            a("aac-256", "AAC 256 kbps", "music.note", "iTunes Plus quality.", .aac, 256),
            a("aac-320", "AAC 320 kbps", "music.note", "The highest AAC bitrate.", .aac, 320),
            a("he-aac", "HE-AAC 64 kbps", "antenna.radiowaves.left.and.right", "Very small files for podcasts and streams.", .heAAC, 64),
            a("alac", "Apple Lossless", "waveform.badge.plus", "Bit-perfect and about half the size of WAV.", .alac),
            a("wav-16", "WAV 16-bit", "waveform", "Uncompressed CD-quality PCM.", .pcm16, 0, .wav),
            a("wav-24", "WAV 24-bit", "waveform", "Uncompressed studio PCM.", .pcm24, 0, .wav),
            a("aiff", "AIFF", "waveform.path", "Uncompressed PCM for Mac audio apps.", .pcm16, 0, .aiff),
            a("caf-opus", "Opus", "waveform.circle", "Modern, efficient Opus (.opus) that plays in browsers and most players.", .opus, 128, .opus, requirements: [.opusInCAF]),
            a("caf-flac", "FLAC", "waveform.circle.fill", "Lossless FLAC (.flac) with tags and cover art.", .flac, 0, .flac, requirements: [.flacInCAF]),
            preset("audiobook", "Audiobook (M4B)", .audio, "book.closed", "AAC audiobook with chapters. Merge several files to get one chapter each.") { s in
                s = EncodeSettings(kind: .audio, container: .m4b)
                s.audio = AudioSettings(codec: .aac, bitrateKbps: 96)
                s.audio.tracks = .first
                s.options.preserveChapters = true
            },
        ]
    }

    // MARK: Images

    public static var images: [Preset] {
        func i(_ id: String, _ name: String, _ icon: String, _ summary: String, _ format: ContainerFormat, quality: Double = 0.8) -> Preset {
            preset(id, name, .images, icon, summary) { s in
                s = EncodeSettings(kind: .image, container: format)
                s.image = ImageSettings(format: format, quality: quality)
            }
        }
        return [
            i("heic", "HEIC", "photo", "Half the size of JPEG at the same quality.", .heic),
            i("jpeg", "JPEG", "photo.fill", "Universal photos.", .jpeg, quality: 0.85),
            i("png", "PNG", "photo.on.rectangle", "Lossless, with transparency.", .png),
            i("tiff", "TIFF", "doc.richtext", "Lossless, for print and archiving.", .tiff),
            i("webp", "WebP", "globe", "Web images (only if this Mac can write WebP).", .webp),
            i("avif", "AVIF", "photo.badge.checkmark", "Next-generation web images.", .avif, quality: 0.7),
            i("gif-still", "GIF", "photo.artframe", "For old software that needs GIF.", .gif),
            preset("pdf", "PDF (stitch images)", .images, "doc.on.doc", "Combines the selected images into one PDF, one per page.") { s in
                s = EncodeSettings(kind: .pdf, container: .pdf)
            },
            preset("jpeg-web-2048", "JPEG for web (2048 px)", .images, "arrow.down.left.and.arrow.up.right", "Resized to 2048 px on the long edge, metadata removed.") { s in
                s = EncodeSettings(kind: .image, container: .jpeg)
                s.image = ImageSettings(format: .jpeg, quality: 0.8, maxPixelSize: 2048)
                s.image.stripMetadata = true
            },
            preset("live-still", "Live Photo → still (HEIC)", .images, "livephoto", "Keeps the still of a Live Photo; drop the .mov with a video preset for the motion.") { s in
                s = EncodeSettings(kind: .image, container: .heic)
                s.image = ImageSettings(format: .heic, quality: 0.85)
            },
        ]
    }
}
