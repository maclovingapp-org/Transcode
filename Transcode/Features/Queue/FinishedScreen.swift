import AppKit
import SwiftUI
import TranscodeCore

/// Finished: every converted file, how it was made, and where it is.
struct FinishedScreen: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: JobID?
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let items = filtered
        let selected = items.first { $0.id == selectedID } ?? items.first
        VStack(spacing: 0) {
            TopBar {
                BarTitle(title: "Finished", subtitle: totals)
                Spacer(minLength: 8)
                BarSearchField(text: $search, prompt: "Find a finished file", focus: $searchFocused)
                    .accessibilityLabel("Search finished files")
                BarGroup {
                    Button {
                        model.alert = AppAlert(
                            title: String(localized: "Clear the Finished list?"),
                            message: String(localized: "This only empties the list. Your converted files stay where they are."),
                            confirm: String(localized: "Clear List"), cancel: String(localized: "Cancel"), destructive: true
                        ) { model.queue.clearFinished() }
                    } label: {
                        Label("Clear List", systemImage: "trash")
                    }
                    .buttonStyle(BarButtonStyle())
                    .labelStyle(.titleAndIcon)
                    .disabled(model.queue.finishedItems.isEmpty)
                    .help("Empties this list. Your converted files stay where they are.")
                }
                .fixedSize()
            }
            .background { FindShortcut { searchFocused = true } }

            if items.isEmpty {
                ContentUnavailableView {
                    Label(search.isEmpty ? "Nothing converted yet" : "No matches", systemImage: search.isEmpty ? "checkmark.circle" : "magnifyingglass")
                } description: {
                    Text(search.isEmpty
                         ? "Files you convert appear here, ready to open, compare or drag into Finder."
                         : "No finished file has “\(search)” in its name.")
                } actions: {
                    if search.isEmpty {
                        Button("Go to Queue") { model.sidebarSelection = .queue }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    List(selection: Binding(get: { selected?.id }, set: { selectedID = $0 })) {
                        ForEach(items) { item in
                            FinishedRow(item: item)
                                .tag(item.id)
                                .onDrag {
                                    guard let url = item.result?.outputURL else { return NSItemProvider() }
                                    return NSItemProvider(contentsOf: url) ?? NSItemProvider()
                                }
                                .contextMenu { JobContextMenu(item: item) }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .contextMenu(forSelectionType: JobID.self) { _ in } primaryAction: { ids in
                        if let id = ids.first, let url = items.first(where: { $0.id == id })?.result?.outputURL { NSWorkspace.shared.open(url) }
                    }
                    .frame(maxWidth: .infinity)
                    if let selected {
                        SidePanel { FinishedDetail(item: selected) }
                    }
                }
            }
        }
    }

    private var filtered: [JobItem] {
        let all = model.queue.finishedItems.sorted { $0.addedAt > $1.addedAt }
        guard !search.isEmpty else { return all }
        return all.filter { ($0.result?.outputURL.lastPathComponent ?? $0.displayName).localizedCaseInsensitiveContains(search)
            || $0.displayName.localizedCaseInsensitiveContains(search) }
    }

    private var totals: String {
        let items = model.queue.finishedItems
        guard !items.isEmpty else { return String(localized: "No files yet") }
        let inBytes = items.compactMap { $0.info?.fileSize }.reduce(0, +)
        let outBytes = items.compactMap { $0.result?.outputBytes }.reduce(0, +)
        let n = items.count == 1 ? String(localized: "1 file") : String(localized: "\(items.count) files")
        return inBytes > 0 ? "\(n) · \(formatBytes(inBytes)) → \(formatBytes(outBytes))" : n
    }
}

/// ⌘F focuses the screen's search field.
struct FindShortcut: View {
    let action: () -> Void

    var body: some View {
        Button("Find", action: action)
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}

private struct FinishedRow: View {
    let item: JobItem

    var body: some View {
        HStack(spacing: 12) {
            JobThumbnail(item: item)
                .frame(width: 56, height: 32)
                .modifier(KindFrame(item: item, radius: 5, hugs: true))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.result?.outputURL.lastPathComponent ?? item.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let saved = savedPercent(item) {
                Text(saved)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(saved.hasPrefix("−") ? Studio.greenText : .secondary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts: [String] = []
        if let r = item.result {
            if let inBytes = item.info?.fileSize, inBytes > 0 { parts.append("\(formatBytes(inBytes)) → \(formatBytes(r.outputBytes))") }
            parts.append(FileManager.default.displayName(atPath: r.outputURL.deletingLastPathComponent().path))
        }
        return parts.joined(separator: " · ")
    }
}

/// "−55%", "+12%", "Same": how much smaller or larger the new file is.
func savedPercent(_ item: JobItem) -> String? {
    guard let out = item.result?.outputBytes, let inBytes = item.info?.fileSize, inBytes > 0 else { return nil }
    let change = Double(out - inBytes) / Double(inBytes)
    if abs(change) < 0.01 { return String(localized: "Same") }
    return change < 0 ? "−\(Int((-change * 100).rounded()))%" : "+\(Int((change * 100).rounded()))%"
}

private struct FinishedDetail: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                JobThumbnail(item: item)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .modifier(KindFrame(item: item))
                Text(item.result?.outputURL.lastPathComponent ?? item.displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let inBytes = item.info?.fileSize, let r = item.result, inBytes > 0 {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(SizeText.change(from: inBytes, to: r.outputBytes).capitalized(with: nil))
                            .font(.title.weight(.semibold))
                        Text("\(formatBytes(inBytes)) → \(formatBytes(r.outputBytes))").foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 8) {
                    if let url = item.result?.outputURL {
                        PanelButton(title: "Open", symbol: "arrow.up.forward.app", prominent: true) { NSWorkspace.shared.open(url) }
                        PanelButton(title: "Show in Finder", symbol: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    PanelButton(title: "Compare Before and After", symbol: "rectangle.split.2x1") { model.compareItem = item }
                    PanelButton(title: "Convert Again", symbol: "arrow.clockwise") {
                        Task { await model.queue.convert([item.id]) }
                        model.sidebarSelection = .queue
                    }
                }
                if !madeRows.isEmpty {
                    InfoGroup(title: "How It Was Made", rows: madeRows)
                }
                if let folder = item.result?.outputURL.deletingLastPathComponent() {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Saved In").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        Text((folder.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(2)
                            .truncationMode(.head)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(16)
        }
    }

    private var madeRows: [(String, String)] {
        guard let s = model.queue.effectiveSettings(item) else { return [] }
        var rows = PresetDescription.rows(s).prefix(7).map { ($0.0, $0.1) }
        if let r = item.result {
            rows.append((String(localized: "Took"), "\(formatDuration(r.elapsed))\(r.averageFPS > 0 ? " · \(Int(r.averageFPS)) fps" : "")"))
        }
        return rows
    }
}
