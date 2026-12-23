import SwiftUI
import TranscodeCore

/// Live preview of the current picture settings on a scrubbable frame, with an A/B split.
/// Frames are decoded by VideoToolbox and processed through the same Core Image/Metal graph as the encode.
struct PreviewPanel: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    var large = false
    @State private var time: Double = 0
    @State private var original: CGImage?
    @State private var processed: CGImage?
    @State private var split: Double = 0.5
    @State private var loading = false

    private var duration: Double { item.info?.duration ?? 0 }

    var body: some View {
        VStack(spacing: Tokens.Spacing.s) {
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.black)
                    if let processed, let original {
                        let img = Image(decorative: processed, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        let before = Image(decorative: original, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        if aspectChanged(original, processed) {
                            // Different framing (rotation / crop / exact size): a wipe would mislead, so compare side by side.
                            HStack(spacing: 6) {
                                before.overlay(alignment: .topLeading) { Badge(text: String(localized: "Before")).padding(6) }
                                img.overlay(alignment: .topTrailing) { Badge(text: String(localized: "After"), prominent: true).padding(6) }
                            }
                            .padding(6)
                        } else {
                            ZStack {
                                img
                                before
                                    .mask(alignment: .leading) {
                                        Rectangle().frame(width: geo.size.width * split)
                                    }
                                Rectangle()
                                    .fill(.black.opacity(0.5))
                                    .frame(width: 3.5)
                                    .position(x: geo.size.width * split, y: geo.size.height / 2)
                                Rectangle()
                                    .fill(.white)
                                    .frame(width: 1.5)
                                    .position(x: geo.size.width * split, y: geo.size.height / 2)
                            }
                            .overlay(alignment: .topLeading) { Badge(text: String(localized: "Before")).padding(6) }
                            .overlay(alignment: .topTrailing) { Badge(text: String(localized: "After"), prominent: true).padding(6) }
                        }
                    } else {
                        ProgressView().tint(.white)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    split = min(1, max(0, v.location.x / max(1, geo.size.width)))
                })
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .accessibilityLabel("Before and after preview")
            .accessibilityAdjustableAction { dir in
                split = dir == .increment ? min(1, split + 0.1) : max(0, split - 0.1)
            }

            if duration > 0 {
                HStack {
                    PixelIcon("video").foregroundStyle(.secondary)
                    DeckFader(value: $time, in: 0...max(0.1, duration)) { editing in
                        if !editing { Task { await render() } }
                    }
                    Text(formatDuration(time)).technical().foregroundStyle(.secondary).frame(width: 44)
                }
            }
        }
        .task(id: settingsKey) { await render() }
    }

    private func aspectChanged(_ a: CGImage, _ b: CGImage) -> Bool {
        let ra = Double(a.width) / Double(max(1, a.height)), rb = Double(b.width) / Double(max(1, b.height))
        return abs(ra - rb) / ra > 0.03
    }

    /// Re-render when anything that affects the picture changes.
    private var settingsKey: Int {
        var h = Hasher()
        h.combine(item.id)
        h.combine(model.queue.effectiveSettings(item))
        h.combine(Int(time * 10))
        return h.finalize()
    }

    private func render() async {
        guard let info = item.info, let caps = model.capabilities else { return }
        let url = item.primaryURL
        let t = time
        let maxPixel = large ? 1600 : 900
        let frame: CGImage?
        if info.kind == .image {
            frame = await Task.detached(priority: .userInitiated) { ThumbnailService.imageThumbnail(url, maxPixel: maxPixel) }.value
        } else {
            frame = await ThumbnailService.frame(url, at: t, maxPixel: maxPixel)
        }
        guard let frame else { return }
        var settings = model.queue.effectiveSettings(item) ?? EncodeSettings()
        settings.targetSize = nil
        if settings.picture.crop.mode == .auto { settings.picture.crop = CropSettings() }
        let plan = try? SettingsResolver.resolve(settings: settings, info: info, capabilities: caps, allowSoftware: true)
        let processing = plan?.video?.processing
        let displayWidth = info.primaryVideo?.displayWidth ?? frame.width
        let out = await Task.detached(priority: .userInitiated) {
            FrameProcessor.preview(source: frame, processing: processing, displayWidth: displayWidth)
        }.value
        original = frame
        processed = out ?? frame
    }
}
