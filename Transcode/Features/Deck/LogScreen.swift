import AppKit
import SwiftUI
import TranscodeCore

/// LOG: every finished file, and how each one was made.
struct LogScreen: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: JobID?
    @State private var search = ""

    var body: some View {
        let items = filtered
        let selected = items.first { $0.id == selectedID } ?? items.first
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                ScreenTitle(String(format: "LOG·%02d", model.queue.finishedItems.count), subtitle: totals)
                TextField("Find a finished file", text: $search)
                    .accessibilityLabel("Search finished files")
                    .padding(.top, QueueColumn.stepsGap)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            row(item, selected: item.id == selected?.id)
                        }
                    }
                }
                .padding(.top, 10)
                .frame(maxHeight: .infinity)
                .overlay {
                    if items.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(search.isEmpty ? "NOTHING CONVERTED YET" : "NO MATCHES").font(Deck.display(26))
                            Text("Finished files appear here, ready to open, compare or drag into Finder.")
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundStyle(Deck.inkSecondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.top, 16)
                    }
                }
                HStack {
                    Text("Drag a row into Finder or another app.").font(Deck.monoSmall).foregroundStyle(Deck.inkSecondary)
                    Spacer()
                    Button("Clear log") { model.queue.clearFinished() }
                        .buttonStyle(.deckGhost)
                        .disabled(model.queue.finishedItems.isEmpty)
                        .deckHelp("Removes these entries from the list. Your converted files stay where they are.")
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 22)
            .frame(width: Deck.Size.leftColumn)

            Group {
                if let selected {
                    LogDetail(item: selected)
                } else {
                    Color.clear
                }
            }
            .padding(.leading, Deck.Size.panelLeading)
            .padding(.trailing, Deck.Size.panelTrailing)
            .padding(.top, Deck.Size.screenTop + 4)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var filtered: [JobItem] {
        let all = model.queue.finishedItems.sorted { $0.addedAt > $1.addedAt }
        guard !search.isEmpty else { return all }
        return all.filter { $0.displayName.localizedCaseInsensitiveContains(search) }
    }

    private var totals: String {
        let items = model.queue.finishedItems
        let inBytes = items.compactMap { $0.info?.fileSize }.reduce(0, +)
        let outBytes = items.compactMap { $0.result?.outputBytes }.reduce(0, +)
        return inBytes > 0 ? "\(formatBytes(inBytes)) → \(formatBytes(outBytes))" : String(localized: "this session")
    }

    private func row(_ item: JobItem, selected: Bool) -> some View {
        HStack {
            Text((item.result?.outputURL.lastPathComponent ?? item.displayName).uppercased())
                .font(Deck.display(22))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let saved = savedPercent(item) {
                Text(saved).font(Deck.display(22))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? Deck.onInverse : Deck.ink)
        .background(selected ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.horizontal, -10)
        .contentShape(Rectangle())
        .onTapGesture { selectedID = item.id }
        .onTapGesture(count: 2) { if let url = item.result?.outputURL { NSWorkspace.shared.open(url) } }
        .onDrag {
            guard let url = item.result?.outputURL else { return NSItemProvider() }
            return NSItemProvider(contentsOf: url) ?? NSItemProvider()
        }
        .contextMenu { JobContextMenu(item: item) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { selectedID = item.id }
    }
}

func savedPercent(_ item: JobItem) -> String? {
    guard let out = item.result?.outputBytes, let inBytes = item.info?.fileSize, inBytes > 0 else { return nil }
    let change = Double(out - inBytes) / Double(inBytes)
    if abs(change) < 0.01 { return "SAME" }
    return change < 0 ? "−\(Int((-change * 100).rounded()))%" : "+\(Int((change * 100).rounded()))%"
}

private struct LogDetail: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(item.result?.outputURL.lastPathComponent ?? item.displayName)").deckCaption().lineLimit(1)
            HStack(alignment: .bottom, spacing: 20) {
                Text(savedPercent(item) ?? "DONE").font(Deck.display(140)).lineLimit(1).minimumScaleFactor(0.5)
                VStack(alignment: .leading, spacing: 4) {
                    if let inBytes = item.info?.fileSize, let r = item.result {
                        Text("\(formatBytes(inBytes)) → \(formatBytes(r.outputBytes))")
                    }
                    if let r = item.result {
                        Text("\(formatDuration(r.elapsed)) · \(Int(r.averageFPS)) fps avg")
                    }
                }
                .font(Deck.mono)
                .padding(.bottom, 14)
            }
            if let summary = item.result?.summary {
                Text(summary).font(.system(size: 14, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
            }
            HStack(spacing: 8) {
                key("OPEN", hint: "THE NEW FILE", primary: true) { if let url = item.result?.outputURL { NSWorkspace.shared.open(url) } }
                key("A/B", hint: "BEFORE · AFTER") { model.compareItem = item }
                key("FINDER", hint: "SHOW IT") {
                    if let url = item.result?.outputURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                key("AGAIN", hint: "CONVERT AGAIN") {
                    Task { await model.queue.convert([item.id]) }
                    model.sidebarSelection = .queue
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("How it was made").deckCaption()
                if let s = model.queue.effectiveSettings(item) {
                    ForEach(PresetDescription.rows(s).prefix(7), id: \.0) { row in
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.0).foregroundStyle(Deck.inkSecondary).frame(width: 130, alignment: .leading)
                            Text(row.1).lineLimit(1)
                        }
                        .font(.system(size: 13, design: .monospaced))
                    }
                }
                if let folder = item.result?.outputURL.deletingLastPathComponent() {
                    HStack {
                        Text("Saved to").foregroundStyle(Deck.inkSecondary).frame(width: 130, alignment: .leading)
                        Text(folder.path(percentEncoded: false)).lineLimit(1).truncationMode(.head)
                    }
                    .font(.system(size: 13, design: .monospaced))
                }
            }
            .deckPanel()
            Spacer(minLength: 0)
        }
    }

    private func key(_ word: String, hint: String, primary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(word).font(Deck.display(28))
                Text(hint).font(.system(size: 10, design: .monospaced)).opacity(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 66)
            .foregroundStyle(primary ? Deck.onInverse : Deck.ink)
            .background(primary ? Deck.inverse : Deck.panel, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Presets

/// PRE › Manage presets: the library, and what each preset makes.
struct PresetLibraryScreen: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: String?

    var body: some View {
        let selected = selectedID.flatMap { model.presets.preset(id: $0) } ?? model.queue.globalPreset
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                ScreenTitle("PRESETS",
                            subtitle: String(localized: "\(model.presets.all.count - model.presets.user.count) built in · \(model.presets.user.count) yours"))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.presets.groups, id: \.self) { group in
                            Text(group.displayName).deckCaption().padding(.top, 12).padding(.bottom, 4)
                            ForEach(model.presets.presets(in: group)) { p in
                                let on = p.id == selected?.id
                                HStack {
                                    Text(p.name.uppercased()).font(Deck.display(22)).lineLimit(1)
                                    Spacer()
                                    Text(p.isBuiltIn ? "built in" : "yours").font(Deck.monoSmall).opacity(0.7)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 3)
                                .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                                .background(on ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .padding(.horizontal, -10)
                                .contentShape(Rectangle())
                                .onTapGesture { selectedID = p.id }
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
                                .accessibilityAction { selectedID = p.id }
                            }
                        }
                    }
                }
                .padding(.top, QueueColumn.stepsGap - 12)
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 22)
            .frame(width: Deck.Size.leftColumn)

            Group {
                if let selected {
                    PresetEditor(preset: selected).id(selected.id)
                }
            }
            .padding(.leading, Deck.Size.panelLeading)
            .padding(.trailing, Deck.Size.panelTrailing)
            .padding(.top, Deck.Size.screenTop + 4)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct PresetEditor: View {
    @Environment(AppModel.self) private var model
    let preset: Preset
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(preset.isBuiltIn ? "Built-in preset" : "Your preset").deckCaption()
            if preset.isBuiltIn {
                Text(preset.name.uppercased()).font(Deck.display(40))
            } else {
                TextField("Preset name", text: $name)
                    .font(Deck.display(32))
                    .onSubmit { model.presets.rename(preset.id, to: name) }
            }
            if !preset.summary.isEmpty {
                Text(preset.summary).font(.system(size: 14, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
            }
            VStack(spacing: 0) {
                ForEach(PresetDescription.rows(preset.settings), id: \.0) { row in
                    HStack {
                        Text(row.0).deckCaption().frame(width: 130, alignment: .leading)
                        Text(row.1.uppercased()).font(Deck.display(22)).lineLimit(1)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    .overlay(alignment: .bottom) { Rectangle().fill(Deck.line).frame(height: 1) }
                }
            }
            .deckPanel(padding: 12)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if !preset.isBuiltIn {
                    Button("Delete") {
                        model.deckAlert = DeckAlert(title: "DELETE PRESET?",
                                                    message: String(localized: "\(preset.name) is removed from your presets. Files already converted aren't affected."),
                                                    confirm: "DELETE", cancel: "KEEP", destructive: true) {
                            model.presets.remove(preset.id)
                        }
                    }
                    .foregroundStyle(Deck.red)
                }
                Spacer(minLength: 0)
                Button("Duplicate") { model.presets.add(preset.duplicatedForEditing()) }
                Button("USE FOR QUEUE") {
                    model.queue.globalPresetID = preset.id
                    model.queue.refreshAllSummaries()
                    model.sidebarSelection = .queue
                }
                .buttonStyle(DeckButtonStyle(kind: .primary, height: 44))
            }
            .buttonStyle(DeckButtonStyle(kind: .panel, height: 44))
        }
        .onAppear { name = preset.name }
    }
}

/// A screen's title row, in the same size and place as READY on the queue: title left, a short fact right.
struct ScreenTitle: View {
    let title: String
    let subtitle: String

    init(_ title: String, subtitle: String) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        HStack(alignment: .lastTextBaseline) {
            Text(title)
                .font(Deck.display(46))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            Text(subtitle)
                .font(Deck.mono)
                .foregroundStyle(Deck.inkSecondary)
                .lineLimit(1)
        }
        .frame(height: QueueColumn.titleHeight, alignment: .bottom)
        .padding(.top, QueueColumn.titleTop)
    }
}
