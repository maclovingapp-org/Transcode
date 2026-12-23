import SwiftUI
import TranscodeCore

/// Trim handles and removable sections over a filmstrip, like QuickTime's trim bar.
/// Drags edit local state and commit once on release, so the queue isn't re-saved on every pixel.
struct TimelineEditor: View {
    let item: JobItem
    let editor: SettingsEditor
    let duration: Double

    @State private var thumbnails: [CGImage] = []
    @State private var drag: DragState?

    private struct DragState {
        var trimStart: Double
        var trimEnd: Double
        var removed: [TimeSpan]
    }

    private enum Handle: Equatable { case start, end, cutStart(Int), cutEnd(Int), cutBody(Int, grabOffset: Double) }

    private var committed: DragState {
        DragState(trimStart: item.overrides.trimStart ?? 0, trimEnd: item.overrides.trimEnd ?? duration,
                  removed: item.overrides.removedRanges ?? [])
    }

    private var current: DragState { drag ?? committed }

    private var keptDuration: Double {
        let s = current
        let cut = s.removed.reduce(0) { total, r in
            total + max(0, min(r.end, s.trimEnd) - max(r.start, s.trimStart))
        }
        return max(0, s.trimEnd - s.trimStart - cut)
    }

    private var isEdited: Bool {
        item.overrides.trimStart != nil || item.overrides.trimEnd != nil || !(item.overrides.removedRanges ?? []).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                strip(width: geo.size.width)
            }
            .frame(height: 52)
            HStack {
                Text(formatDuration(current.trimStart)).technical().foregroundStyle(.secondary)
                Spacer()
                Text(isEdited ? "Keeps \(formatDuration(keptDuration)) of \(formatDuration(duration))" : "Drag the red edges to trim")
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatDuration(current.trimEnd)).technical().foregroundStyle(.secondary)
            }
            HStack {
                Button(action: addSection) { Label { Text("Remove a Section") } icon: { PixelIcon("scissors", size: 12) } }
                    .deckHelp("Adds a section to cut out. Drag it into place and drag its edges to size it.")
                Spacer()
                if isEdited {
                    Button("Reset") { commit(DragState(trimStart: 0, trimEnd: duration, removed: [])) }
                }
            }
            
        }
        .task(id: item.id) { await loadThumbnails() }
    }

    // MARK: Strip

    private func strip(width: CGFloat) -> some View {
        let s = current
        let x = { (t: Double) -> CGFloat in CGFloat(t / max(0.001, duration)) * width }
        return ZStack(alignment: .leading) {
            filmstrip(width: width)
            // Outside the trim.
            Rectangle().fill(.black.opacity(0.55)).frame(width: max(0, x(s.trimStart)))
            Rectangle().fill(.black.opacity(0.55)).frame(width: max(0, width - x(s.trimEnd))).offset(x: x(s.trimEnd))
            // Removed sections.
            ForEach(Array(s.removed.enumerated()), id: \.offset) { i, r in
                removedSection(i, r, x: x)
            }
            // Kept selection outline + trim handles.
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Deck.red, lineWidth: 3)
                .frame(width: max(12, x(s.trimEnd) - x(s.trimStart)))
                .offset(x: x(s.trimStart))
                .allowsHitTesting(false)
            handle(.start).offset(x: x(s.trimStart))
            handle(.end).offset(x: x(s.trimEnd) - 12)
        }
        .frame(width: width, height: 52)
        .clipShape(.rect(cornerRadius: 6))
        .contentShape(Rectangle())
        .gesture(dragGesture(width: width))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Timeline")
        .accessibilityValue("Keeps \(formatDuration(keptDuration)) of \(formatDuration(duration))")
    }

    private func filmstrip(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if thumbnails.isEmpty {
                Rectangle().fill(.quaternary)
                    .overlay {
                        PixelIcon(item.kind == .audio ? "audio-waveform" : "video", size: 12)
                            .foregroundStyle(.secondary)
                    }
            } else {
                ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, cg in
                    Image(decorative: cg, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: width / CGFloat(thumbnails.count), height: 52)
                        .clipped()
                }
            }
        }
        .frame(width: width, height: 52)
    }

    private func removedSection(_ i: Int, _ r: TimeSpan, x: (Double) -> CGFloat) -> some View {
        let w = max(10, x(r.end) - x(r.start))
        return ZStack {
            Rectangle().fill(Color.red.opacity(0.45))
            Rectangle().strokeBorder(Color.red, lineWidth: 2)
            if w > 34 {
                Button {
                    var s = committed
                    if s.removed.indices.contains(i) { s.removed.remove(at: i) }
                    commit(s)
                } label: {
                    PixelIcon("close", size: 12)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .red)
                }
                .buttonStyle(.plain)
                .deckHelp("Keep this section")
            }
        }
        .frame(width: w, height: 52)
        .offset(x: x(r.start))
    }

    private func handle(_ h: Handle) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(Deck.red)
            .frame(width: 12, height: 52)
            .overlay {
                Capsule().fill(.black.opacity(0.45)).frame(width: 2, height: 18)
            }
            .allowsHitTesting(false)
    }

    // MARK: Interaction

    @State private var active: Handle?

    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                let toTime = { (px: CGFloat) -> Double in min(duration, max(0, Double(px / max(1, width)) * duration)) }
                if active == nil { active = hitTest(g.startLocation.x, width: width, toTime: toTime) }
                guard let active else { return }
                var s = drag ?? committed
                let t = toTime(g.location.x)
                let minGap = max(0.1, duration * 0.005)
                switch active {
                case .start: s.trimStart = min(t, s.trimEnd - minGap)
                case .end: s.trimEnd = max(t, s.trimStart + minGap)
                case .cutStart(let i): if s.removed.indices.contains(i) { s.removed[i].start = min(t, s.removed[i].end - minGap) }
                case .cutEnd(let i): if s.removed.indices.contains(i) { s.removed[i].end = max(t, s.removed[i].start + minGap) }
                case .cutBody(let i, let grab):
                    if s.removed.indices.contains(i) {
                        let len = s.removed[i].duration
                        let start = min(duration - len, max(0, t - grab))
                        s.removed[i] = TimeSpan(start: start, end: start + len)
                    }
                }
                drag = s
            }
            .onEnded { _ in
                if let s = drag { commit(s) }
                drag = nil
                active = nil
            }
    }

    private func hitTest(_ px: CGFloat, width: CGFloat, toTime: (CGFloat) -> Double) -> Handle? {
        let s = committed
        let x = { (t: Double) -> CGFloat in CGFloat(t / max(0.001, duration)) * width }
        let tolerance: CGFloat = 10
        // Section edges first (they sit inside the trim), then section bodies, then the trim handles.
        for (i, r) in s.removed.enumerated() {
            if abs(px - x(r.start)) < tolerance / 1.5 { return .cutStart(i) }
            if abs(px - x(r.end)) < tolerance / 1.5 { return .cutEnd(i) }
        }
        for (i, r) in s.removed.enumerated() where px > x(r.start) && px < x(r.end) {
            return .cutBody(i, grabOffset: toTime(px) - r.start)
        }
        if abs(px - x(s.trimStart)) < tolerance * 1.6 { return .start }
        if abs(px - x(s.trimEnd)) < tolerance * 1.6 { return .end }
        // Anywhere else: move whichever trim edge is closer.
        return abs(px - x(s.trimStart)) < abs(px - x(s.trimEnd)) ? .start : .end
    }

    private func addSection() {
        var s = committed
        // Middle of the longest part that's still kept.
        var parts = [TimeSpan(start: s.trimStart, end: s.trimEnd)]
        for r in s.removed.sorted(by: { $0.start < $1.start }) {
            parts = parts.flatMap { p -> [TimeSpan] in
                guard r.end > p.start, r.start < p.end else { return [p] }
                return [TimeSpan(start: p.start, end: max(p.start, r.start)), TimeSpan(start: min(p.end, r.end), end: p.end)].filter { $0.duration > 0.05 }
            }
        }
        guard let longest = parts.max(by: { $0.duration < $1.duration }), longest.duration > 0.3 else { return }
        let len = min(longest.duration * 0.4, max(0.5, duration * 0.1))
        let mid = (longest.start + longest.end) / 2
        s.removed.append(TimeSpan(start: mid - len / 2, end: mid + len / 2))
        commit(s)
    }

    private func commit(_ s: DragState) {
        editor.bindOverride(\.trimStart).wrappedValue = s.trimStart > 0.01 ? s.trimStart : nil
        editor.bindOverride(\.trimEnd).wrappedValue = s.trimEnd < duration - 0.01 ? s.trimEnd : nil
        let removed = s.removed.filter { $0.duration > 0.05 }.sorted { $0.start < $1.start }
        editor.bindOverride(\.removedRanges).wrappedValue = removed.isEmpty ? nil : removed
    }

    private func loadThumbnails() async {
        guard item.kind == .video, duration > 0 else { return }
        let url = item.primaryURL
        let count = 10
        var images: [CGImage] = []
        for i in 0..<count {
            let t = duration * (Double(i) + 0.5) / Double(count)
            if let cg = await ThumbnailService.frame(url, at: t, maxPixel: 180) { images.append(cg) }
            if Task.isCancelled { return }
        }
        thumbnails = images
    }
}
