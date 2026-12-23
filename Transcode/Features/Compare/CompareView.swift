import SwiftUI
import TranscodeCore

/// Before/after at the same timestamp: side-by-side or an A/B wipe.
struct CompareView: View {
    @Environment(\.dismiss) private var dismiss
    let item: JobItem
    @State private var time: Double = 0
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var mode = Mode.wipe
    @State private var split = 0.5

    enum Mode: String, CaseIterable { case wipe, sideBySide }

    private var duration: Double { item.result?.mediaDuration ?? item.info?.duration ?? 0 }

    var body: some View {
        VStack(spacing: Tokens.Spacing.m) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Compare").font(.system(.title3, design: .monospaced).weight(.semibold))
                    if let r = item.result { Text(r.summary).foregroundStyle(.secondary) }
                }
                Spacer()
                DeckPicker("Mode", selection: $mode) {
                    Text("Wipe").tag(Mode.wipe)
                    Text("Side by side").tag(Mode.sideBySide)
                }
                .deckPickerStyle(.segmented)
                .fixedSize()
                .labelsHidden()
            }
            GeometryReader { geo in
                Group {
                    if let before, let after {
                        switch mode {
                        case .sideBySide:
                            HStack(spacing: 8) {
                                labeled(before, String(localized: "Original"))
                                labeled(after, String(localized: "Converted"))
                            }
                        case .wipe:
                            ZStack {
                                image(after)
                                image(before).mask(alignment: .leading) { Rectangle().frame(width: geo.size.width * split) }
                                Rectangle().fill(.white).frame(width: 2).position(x: geo.size.width * split, y: geo.size.height / 2)
                            }
                            .overlay(alignment: .topLeading) { Badge(text: String(localized: "Original")).padding(8) }
                            .overlay(alignment: .topTrailing) { Badge(text: String(localized: "Converted"), prominent: true).padding(8) }
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onChanged { split = min(1, max(0, $0.location.x / geo.size.width)) })
                        }
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .background(.black, in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            if duration > 0 {
                HStack {
                    DeckFader(value: $time, in: 0...duration) { editing in if !editing { Task { await load() } } }
                    Text(formatDuration(time)).technical().frame(width: 50)
                }
            }
            HStack {
                if let url = item.result?.outputURL {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(minWidth: 860, minHeight: 600)
        .task { await load() }
    }

    private func image(_ cg: CGImage) -> some View {
        Image(decorative: cg, scale: 1).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func labeled(_ cg: CGImage, _ label: String) -> some View {
        image(cg).overlay(alignment: .top) { Badge(text: label).padding(8) }
    }

    private func load() async {
        guard let out = item.result?.outputURL else { return }
        let kind = item.info?.kind ?? item.kind
        if kind == .image {
            let src = item.primaryURL
            async let b = Task.detached(priority: .userInitiated) { ThumbnailService.imageThumbnail(src, maxPixel: 1800) }.value
            async let a = Task.detached(priority: .userInitiated) { ThumbnailService.imageThumbnail(out, maxPixel: 1800) }.value
            (before, after) = await (b, a)
        } else {
            let offset = item.overrides.trimStart ?? 0
            async let b = ThumbnailService.frame(item.primaryURL, at: time + offset, maxPixel: 1800)
            async let a = ThumbnailService.frame(out, at: time, maxPixel: 1800)
            (before, after) = await (b, a)
        }
    }
}
