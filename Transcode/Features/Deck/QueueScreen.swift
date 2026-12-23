import AppKit
import SwiftUI
import TranscodeCore

/// The main screen: the queue on the left, whatever the selection needs on the right.
struct QueueScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            QueueColumn()
                .frame(width: Deck.Size.leftColumn)
            QueueRightPanel()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Left column

struct QueueColumn: View {
    @Environment(AppModel.self) private var model

    static let titleTop: CGFloat = Deck.Size.screenTop
    static let titleHeight: CGFloat = 50
    static let stepsGap: CGFloat = 14
    /// Where "1 FILES" starts (no banner): the right column lines up with it.
    static let stepsTop: CGFloat = titleTop + titleHeight + stepsGap

    var body: some View {
        let q = model.queue
        VStack(alignment: .leading, spacing: 0) {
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
            .frame(height: Self.titleHeight, alignment: .bottom)
            .padding(.top, Self.titleTop)
            if !q.items.isEmpty {
                BannerLine().padding(.top, 8)
            }
            StepLabel(number: 1, title: "Files")
                .padding(.top, Self.stepsGap)
            QueueList()
                .padding(.top, 6)
                .frame(maxHeight: .infinity)
            FormatCard()
                .padding(.top, 10)
            SaveToCard()
                .padding(.top, 8)
            PrimaryBar()
                .padding(.top, 10)
        }
        .padding(.horizontal, 30)
        .padding(.bottom, 22)
    }

    private var title: String {
        let n = model.queue.queueItems.count
        if model.queue.items.isEmpty { return "READY" }
        return n == 0 ? "DONE" : String(format: "QUEUE · %02d", n)
    }

    private var subtitle: String {
        let q = model.queue
        if q.items.isEmpty { return String(localized: "nothing added yet") }
        if q.hasWork {
            let finished = q.items.filter { $0.status == .done && $0.progress != nil }.count
            let total = q.activeItems.count + finished
            if let eta = q.activeItems.compactMap({ $0.progress?.etaSeconds }).max(), eta.isFinite, eta > 0 {
                let done = Date().addingTimeInterval(eta).formatted(date: .omitted, time: .shortened)
                return String(localized: "\(finished + 1) of \(total) · all done ≈ \(done)")
            }
            return String(localized: "\(finished + 1) of \(total)")
        }
        if q.queueItems.isEmpty {
            let done = q.items.compactMap(\.result)
            let inBytes = q.items.compactMap { $0.info?.fileSize }.reduce(0, +)
            let outBytes = done.map(\.outputBytes).reduce(0, +)
            return String(localized: "\(done.count) converted · \(formatBytes(inBytes)) → \(formatBytes(outBytes))")
        }
        let inBytes = q.queueItems.compactMap { $0.info?.fileSize }.reduce(0, +)
        return inBytes > 0 ? String(localized: "\(formatBytes(inBytes)) in") : String(localized: "\(q.queueItems.count) files")
    }
}

/// Calm one-line notices: running cool, an update waiting, a scheduled start.
private struct BannerLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.isRunningCool {
                banner("COOL", "Your Mac is warm, so Transcode converts one file at a time.", fill: Deck.amber, ink: Color.black)
            }
            if let v = model.updater.availableVersion {
                HStack(spacing: 10) {
                    Text("UPDATE").font(Deck.display(20)).foregroundStyle(Deck.good)
                    Text(model.updater.installWaitingForQueue ? "\(v) installs when the queue finishes." : "Transcode \(v) is ready.")
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Update") { model.updater.checkForUpdates() }
                        .buttonStyle(DeckButtonStyle(kind: .panel, height: 22))
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .foregroundStyle(Deck.onInverse)
                .background(Deck.inverse, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            if let when = model.queue.scheduledStart {
                HStack(spacing: 10) {
                    Text("AT").font(Deck.display(20))
                    Text("Starts \(when, style: .relative)").font(.system(size: 12, design: .monospaced))
                    Spacer(minLength: 4)
                    Button("Cancel") { model.queue.schedule(at: nil) }
                        .buttonStyle(DeckButtonStyle(kind: .ghost, height: 22))
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Deck.panel, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    private func banner(_ tag: String, _ text: LocalizedStringKey, fill: Color, ink: Color) -> some View {
        HStack(spacing: 10) {
            Text(tag).font(Deck.display(20))
            Text(text).font(.system(size: 12, design: .monospaced)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// Every file: the queue first, then what finished in this session.
private struct QueueList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let items = model.queue.items
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    QueueRow(item: item, selected: model.queue.selection.contains(item.id))
                }
            }
        }
        .scrollIndicators(.automatic)
        .scrollBounceBehavior(.basedOnSize)
        .focusable()
        .focusEffectDisabled()
        .onDeleteCommand { model.queue.remove(model.queue.selection, undoManager: NSApp.keyWindow?.undoManager) }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.space) { model.showPreview.toggle(); return .handled }
        .overlay {
            if items.isEmpty {
                Button { model.openPanel() } label: {
                    VStack(spacing: 8) {
                        PixelIcon("download")
                            .font(.system(size: 28, weight: .light, design: .monospaced))
                            .accessibilityHidden(true)
                        Text("DROP VIDEOS, AUDIO OR IMAGES").font(Deck.display(28))
                        Text("or click to choose files · ⌘O")
                            .font(Deck.monoSmall)
                            .foregroundStyle(Deck.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous)
                        .strokeBorder(Deck.inkTertiary, style: StrokeStyle(lineWidth: 2, dash: [7, 6])))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose files")
                .accessibilityIdentifier("choose-files")
            }
        }
    }

    private func move(_ delta: Int) {
        let items = model.queue.items
        guard !items.isEmpty else { return }
        let current = items.firstIndex { model.queue.selection.contains($0.id) } ?? (delta > 0 ? -1 : items.count)
        let next = max(0, min(items.count - 1, current + delta))
        model.queue.selection = [items[next].id]
    }
}

private struct QueueRow: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let selected: Bool

    var body: some View {
        let (state, stateColor) = stateText
        HStack(alignment: .top, spacing: 12) {
            PixelIcon(PixelIcons.kind(item.info?.kind ?? item.kind))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(item.displayName.uppercased())
                        .font(Deck.display(22))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.customSettings != nil || item.presetID != nil {
                        Text("EDITED")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(lineWidth: 1))
                            .accessibilityLabel("Has its own settings")
                    }
                    Spacer(minLength: 8)
                    Text(state)
                        .font(Deck.display(22))
                        .foregroundStyle(selected ? Deck.onInverse : stateColor)
                        .contentTransition(.numericText())
                }
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .opacity(0.75)
                }
                if let destination {
                    Text(destination)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if item.status.isActive {
                    DeckMeter(value: item.fractionComplete, height: 5, tint: selected ? Deck.onInverse : Deck.ink)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .foregroundStyle(selected ? Deck.onInverse : Deck.ink)
        .background(selected ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .bottom) {
            if !selected { Rectangle().fill(Deck.hairline).frame(height: 1).padding(.horizontal, 12) }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.queue.selection = [item.id]
            if let url = item.result?.outputURL { NSWorkspace.shared.open(url) } else { model.showPreview = true }
        }
        .onTapGesture { select() }
        .contextMenu { JobContextMenu(item: item) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.displayName)
        .accessibilityValue("\(state). \(detail). \(destination ?? "")")
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { select() }
        .accessibilityIdentifier("job-card")
    }

    private func select() {
        if NSEvent.modifierFlags.contains(.command) {
            if model.queue.selection.contains(item.id) { model.queue.selection.remove(item.id) } else { model.queue.selection.insert(item.id) }
        } else {
            model.queue.selection = [item.id]
        }
    }

    private var stateText: (String, Color) {
        switch item.status {
        case .ready:
            if item.isUnsupported { return (String(localized: "CAN'T OPEN"), Deck.red) }
            if item.isAnalyzing {
                if let p = item.prepareProgress { return ("\(Int(p * 100))%", Deck.inkSecondary) }
                return (String(localized: "READING"), Deck.inkSecondary)
            }
            return (String(localized: "READY"), Deck.inkSecondary)
        case .queued, .analyzing: return (String(localized: "NEXT"), Deck.inkSecondary)
        case .running: return ("\(Int((item.fractionComplete * 100).rounded()))%", Deck.ink)
        case .paused: return (String(localized: "PAUSED"), Deck.ink)
        case .finalizing: return (String(localized: "FINISHING"), Deck.ink)
        case .waitingForFolder: return (String(localized: "NEEDS OK"), Deck.warning)
        case .done: return (String(localized: "✓ DONE"), Deck.ink)
        case .failed: return (String(localized: "FAILED"), Deck.red)
        case .cancelled: return (String(localized: "STOPPED"), Deck.inkSecondary)
        }
    }

    /// "→ Desktop › Clip (Transcode).mov": where the new file lands, or where it landed.
    private var destination: String? {
        if let url = item.result?.outputURL {
            let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
            return "✓ \(folder) › \(url.lastPathComponent)"
        }
        guard !item.isUnsupported, item.status != .failed, let p = model.queue.outputPreview(item) else { return nil }
        guard let folder = p.folder else { return String(localized: "→ \(p.fileName) · folder chosen when you convert") }
        return p.replacesOriginal
            ? String(localized: "→ \(folder) › \(p.fileName) · replaces the original")
            : "→ \(folder) › \(p.fileName)"
    }

    private var detail: String {
        switch item.status {
        case .done: return item.result?.summary ?? ""
        case .failed: return item.failure?.message ?? String(localized: "Something went wrong.")
        case .waitingForFolder: return String(localized: "Waiting for your OK to save in this folder")
        case .running, .paused, .finalizing:
            guard let p = item.progress else { return String(localized: "Starting…") }
            var parts: [String] = []
            if p.framesPerSecond > 0 { parts.append("\(Int(p.framesPerSecond)) fps") }
            if p.bytesWritten > 0 { parts.append(formatBytes(p.bytesWritten)) }
            if let eta = formatETA(p.etaSeconds) { parts.append(eta) }
            return parts.joined(separator: " · ")
        case .ready where item.isUnsupported:
            return item.info?.unsupportedReason?.message ?? String(localized: "macOS can't open this file.")
        default:
            return item.planSummary ?? ""
        }
    }
}

// MARK: - Preset box and convert bar

/// "1 FILES": the numbered step labels down the left column.
struct StepLabel: View {
    let number: Int
    let title: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number)").font(Deck.display(22)).foregroundStyle(Deck.ink)
            Text(title).deckCaption()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One step card: the step, what's chosen, a hint, and a Change key.
private struct StepCard: View {
    let number: Int
    let title: LocalizedStringKey
    let value: String
    let hint: String
    let change: LocalizedStringKey
    var icon: String? = nil
    var isOpen = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                StepLabel(number: number, title: title)
                    .frame(width: 96, alignment: .leading)
                if let icon { PixelIcon(icon) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(value.uppercased()).font(Deck.display(24)).lineLimit(1).minimumScaleFactor(0.75)
                    Text(hint).font(Deck.monoSmall).foregroundStyle(Deck.inkSecondary).lineLimit(1).minimumScaleFactor(0.85)
                }
                Spacer(minLength: 8)
                Text(change)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Deck.chip, in: RoundedRectangle(cornerRadius: Deck.Size.smallRadius, style: .continuous))
            }
            .padding(.horizontal, 14)
            .frame(height: 60)
            .background(isOpen ? Deck.keyDown : Deck.panel, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 2 FORMAT: the preset every file uses unless it was edited on its own.
private struct FormatCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        StepCard(number: 2, title: "Format", value: q.globalPreset?.name ?? String(localized: "No preset"), hint: hint,
                 change: "Change ⌘P", icon: q.globalPreset.map(PixelIcons.preset), isOpen: model.showFormatSheet) {
            model.showFormatSheet = true
        }
        .disabled(q.hasWork)
        .accessibilityLabel("Format for all files: \(q.globalPreset?.name ?? "")")
        .accessibilityHint("Opens the list of formats")
        .accessibilityIdentifier("preset-picker")
    }

    /// "MP4 · HEVC · Auto quality": what it makes and what it aims for, short enough to read at a glance.
    private var hint: String {
        var parts: [String] = []
        if let preset = model.queue.globalPreset { parts.append(FormatChip.text(preset.settings)) }
        switch model.queue.sizeMode {
        case .quality:
            let t = model.settings.qualityTier
            parts.append(t == .preset ? String(localized: "Auto quality") : String(localized: "\(t.displayName) quality"))
        case .target(let mb):
            parts.append(mb.rounded() == mb ? String(localized: "Under \(Int(mb)) MB") : String(format: String(localized: "Under %.1f MB"), mb))
        }
        return parts.joined(separator: " · ")
    }
}

/// 3 SAVE TO: where converted files go. Same setting as Settings › Output.
private struct SaveToCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        StepCard(number: 3, title: "Save to", value: SaveToChoice.title(model.settings.outputRule), hint: hint,
                 change: "Change", icon: PixelIcons.saveRule(model.settings.outputRule), isOpen: model.showSaveTo) {
            model.showSaveTo = true
        }
        .disabled(model.queue.hasWork)
        .accessibilityLabel("Save to: \(SaveToChoice.title(model.settings.outputRule))")
        .accessibilityHint("Chooses where converted files go")
        .accessibilityIdentifier("save-to")
    }

    private var hint: String {
        let s = model.settings
        switch s.outputRule {
        case .sameFolder:
            let folders = Set(model.queue.queueItems.map { $0.primaryURL.deletingLastPathComponent() })
            if folders.count == 1, let f = folders.first { return FileManager.default.displayName(atPath: f.path) }
            return String(localized: "The folder each file is in")
        case .fixedFolder: return s.fixedFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? String(localized: "Choose a folder")
        case .ask: return String(localized: "You pick a folder when you convert")
        case .replaceOriginal: return String(localized: "Originals go to the Trash")
        }
    }
}

/// The four places converted files can go, in plain words.
enum SaveToChoice {
    static func title(_ rule: OutputRule) -> String {
        switch rule {
        case .sameFolder: String(localized: "Next to the original")
        case .fixedFolder: String(localized: "One folder")
        case .ask: String(localized: "Ask each time")
        case .replaceOriginal: String(localized: "Replace the original")
        }
    }

    static func detail(_ rule: OutputRule) -> String {
        switch rule {
        case .sameFolder: String(localized: "In the same folder as each file. Never overwrites.")
        case .fixedFolder: String(localized: "Every converted file goes into one folder you choose.")
        case .ask: String(localized: "Choose a folder when you press Convert.")
        case .replaceOriginal: String(localized: "Keeps the name; the original goes to the Trash.")
        }
    }
}

/// The SAVE TO menu: four choices, the file name pattern, and the folder for "One folder".
struct SaveToMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.settings
        VStack(alignment: .leading, spacing: 2) {
            Text("Save converted files").deckCaption().padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
            ForEach([OutputRule.sameFolder, .fixedFolder, .ask, .replaceOriginal], id: \.self) { rule in
                Button { choose(rule) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        PixelIcon(PixelIcons.saveRule(rule))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SaveToChoice.title(rule)).font(.system(size: 13, weight: .semibold, design: .monospaced))
                            Text(rule == .fixedFolder && s.fixedFolderPath != nil
                                 ? (s.fixedFolderPath! as NSString).abbreviatingWithTildeInPath
                                 : SaveToChoice.detail(rule))
                                .font(Deck.monoSmall)
                                .foregroundStyle(Deck.inkSecondary)
                        }
                        Spacer(minLength: 0)
                        Text(s.outputRule == rule ? "✓" : "").font(.system(size: 14, weight: .semibold, design: .monospaced))
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(DeckRowStyle(isOn: s.outputRule == rule))
                .accessibilityAddTraits(s.outputRule == rule ? .isSelected : [])
            }
            Rectangle().fill(Deck.line).frame(height: 1).padding(.vertical, 4)
            HStack {
                Text("File name:").foregroundStyle(Deck.inkSecondary)
                Text(s.namingTemplate)
                Spacer()
                if s.outputRule == .fixedFolder {
                    Button("Choose folder…") { Task { await pickFolder() } }.buttonStyle(.deckLink)
                }
            }
            .font(Deck.monoSmall)
            .padding(.horizontal, 10).padding(.bottom, 6)
        }
        .padding(8)
        .frame(width: 460)
        .background(Deck.float, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Deck.line, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Save converted files")
        .accessibilityIdentifier("save-to-menu")
    }

    private func choose(_ rule: OutputRule) {
        model.settings.outputRule = rule
        if rule == .fixedFolder, model.settings.fixedFolderBookmark == nil {
            Task { await pickFolder() }
        } else {
            model.showSaveTo = false
        }
    }

    private func pickFolder() async {
        if let url = await model.folders.chooseFolder(message: String(localized: "Choose where converted files go.")) {
            model.settings.fixedFolderBookmark = FolderAccess.fileBookmark(url)
            model.settings.fixedFolderPath = url.path
            model.settings.outputRule = .fixedFolder
        } else if model.settings.fixedFolderBookmark == nil {
            model.settings.outputRule = .sameFolder
        }
        model.showSaveTo = false
    }
}

/// QUALITY | SIZE.
struct SizeModeSwitch: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isTarget: Bool = { if case .target = model.queue.sizeMode { true } else { false } }()
        HStack(spacing: 0) {
            segment("BEST QUALITY", on: !isTarget) {
                model.queue.sizeMode = .quality
                model.queue.refreshAllSummaries()
            }
            .accessibilityLabel("Quality")
            segment("SIZE LIMIT", on: isTarget) {
                model.queue.sizeMode = .target(model.queue.customTargetMB)
                model.queue.refreshAllSummaries()
            }
            .accessibilityLabel("Size limit")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("size-mode")
    }

    private func segment(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 9)
                .frame(height: 22)
                .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                .background(on ? Deck.inverse : Deck.chip)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The big bar under the steps: convert, or the state of the conversion, with one line saying where files go.
private struct PrimaryBar: View {
    @Environment(AppModel.self) private var model
    @State private var scheduleOpen = false

    var body: some View {
        VStack(spacing: 6) {
            bar
            HStack(spacing: 10) {
                Text(caption)
                    .font(Deck.monoSmall)
                    .foregroundStyle(Deck.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                if !model.queue.hasWork && !model.queue.readyItems.isEmpty {
                    Button(model.queue.scheduledStart == nil ? "Later…" : "Scheduled") { scheduleOpen.toggle() }
                        .buttonStyle(.deckLink)
                        .font(Deck.monoSmall)
                        .accessibilityLabel("Schedule the conversion")
                        .deckPopover(isPresented: $scheduleOpen, placement: .above) { SchedulePanel() }
                }
            }
        }
    }

    /// "Saves "Clip (Transcode).mov" to Desktop", or what happened.
    private var caption: String {
        let q = model.queue
        let ready = q.readyItems
        if q.items.isEmpty { return String(localized: "Add a file to start") }
        if q.hasWork { return String(localized: "Originals stay as they are") }
        if ready.isEmpty {
            let done = q.items.filter { $0.result != nil }
            if done.count == 1, let url = done.first?.result?.outputURL {
                let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
                return String(localized: "Saved “\(url.lastPathComponent)” to \(folder)")
            }
            return done.isEmpty ? "" : String(localized: "Saved \(done.count) files")
        }
        if ready.count == 1, let item = ready.first, let p = q.outputPreview(item) {
            guard let folder = p.folder else { return String(localized: "You’ll pick a folder for “\(p.fileName)”") }
            return p.replacesOriginal
                ? String(localized: "Replaces “\(item.primaryURL.lastPathComponent)” in \(folder)")
                : String(localized: "Saves “\(p.fileName)” to \(folder)")
        }
        switch model.settings.outputRule {
        case .sameFolder: return String(localized: "Saves \(ready.count) new files next to their originals")
        case .fixedFolder:
            let f = model.settings.fixedFolderPath.map { FileManager.default.displayName(atPath: $0) } ?? "—"
            return String(localized: "Saves \(ready.count) new files to \(f)")
        case .ask: return String(localized: "You’ll pick a folder for \(ready.count) new files")
        case .replaceOriginal: return String(localized: "Replaces \(ready.count) originals")
        }
    }

    @ViewBuilder private var bar: some View {
        let q = model.queue
        let ready = q.readyItems.count
        let finished = q.items.compactMap { $0.result?.outputURL }
        Group {
            if q.hasWork {
                Button { Task { q.isRunning ? await q.pauseAll() : await q.resumeAll() } } label: {
                    HStack(spacing: 14) {
                        ConvertMark(size: 18)
                        Text(q.isRunning ? "CONVERTING · PAUSE" : "PAUSED · RESUME")
                    }
                    .bar(fill: Deck.inverse, ink: Deck.onInverse)
                }
            } else if ready > 0 {
                Button { Task { await q.convertAll() } } label: {
                    Text(ready == 1 ? String(localized: "CONVERT 1 FILE") : String(localized: "CONVERT \(ready) FILES"))
                        .bar(fill: Deck.red, ink: Deck.onRed)
                }
                .accessibilityIdentifier("cluster-convert")
            } else if !finished.isEmpty {
                HStack(spacing: 8) {
                    Button { NSWorkspace.shared.activateFileViewerSelecting(finished) } label: {
                        Text("SHOW IN FINDER").bar(fill: Deck.inverse, ink: Deck.onInverse)
                    }
                    .accessibilityIdentifier("show-in-finder")
                    Button { model.queue.clearFinished() } label: {
                        Text("Convert more")
                            .font(.system(size: 14, weight: .medium, design: .monospaced))
                            .frame(width: 150, height: 58)
                            .background(Deck.panel, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .accessibilityHint("Clears the finished files from the list")
                }
            } else {
                Text("CONVERT")
                    .bar(fill: Deck.chip, ink: Deck.inkTertiary)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Add files first")
            }
        }
        .buttonStyle(.plain)
    }
}

private extension View {
    func bar(fill: Color, ink: Color) -> some View {
        self.font(Deck.display(34))
            .tracking(1)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .foregroundStyle(ink)
            .background(fill, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
            .contentShape(Rectangle())
    }
}

// MARK: - PRE panel

/// The FORMAT sheet: categories down the left, their presets on the right (each says what it makes), and
/// below, what to aim for: the best quality or a size limit. It sits inside the deck window, flat, no shadow.
struct FormatSheet: View {
    @Environment(AppModel.self) private var model
    @State private var group: PresetGroup?

    /// Inside DeckSheet's own 20 pt margin.
    private let gutter: CGFloat = 8

    var body: some View {
        let q = model.queue
        let groups = model.presets.groups
        let shown = group ?? model.presets.preset(id: q.globalPresetID)?.group ?? groups.first
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("CHOOSE A FORMAT").font(Deck.display(26)).accessibilityAddTraits(.isHeader)
                Text(scope).font(Deck.monoSmall).foregroundStyle(Deck.inkSecondary)
            }
            .padding(.horizontal, gutter)
            .padding(.bottom, 18)

            HStack(alignment: .top, spacing: 0) {
                // Categories.
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(groups, id: \.self) { g in
                        let on = g == shown
                        Button { group = g } label: {
                            HStack(spacing: 10) {
                                PixelIcon(PixelIcons.group(g))
                                Text(g.displayName).font(.system(size: 13, weight: on ? .semibold : .regular, design: .monospaced))
                                Spacer(minLength: 6)
                                Text("\(model.presets.presets(in: g).count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(on ? Deck.onInverse.opacity(0.7) : Deck.inkSecondary)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 38)
                            .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                            .background(on ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 196)
                .padding(.leading, gutter - 12)

                Rectangle().fill(Deck.line).frame(width: 1).padding(.horizontal, 14)

                // Presets in the chosen category.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let shown {
                            let presets = model.presets.presets(in: shown)
                            ForEach(Array(presets.enumerated()), id: \.element.id) { i, preset in
                                row(preset, on: preset.id == q.globalPresetID)
                                if i < presets.count - 1 {
                                    Rectangle().fill(Deck.hairline).frame(height: 1).padding(.horizontal, 12)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }
                .scrollIndicators(.automatic)
            }
            .frame(height: 330)

            // What to aim for.
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text("Aim for").deckCaption()
                    SizeModeSwitch()
                    Spacer()
                }
                if case .target = q.sizeMode { TargetSizeChooser(compact: true) } else { QualityChooser() }
            }
            .padding(.horizontal, gutter)
            .padding(.vertical, 16)
            .overlay(alignment: .top) { Rectangle().fill(Deck.line).frame(height: 1) }

            HStack {
                Button("Manage presets…") {
                    model.showFormatSheet = false
                    model.sidebarSelection = .presets
                }
                .buttonStyle(.deckLink)
                Spacer()
                Button("Done") { model.showFormatSheet = false }
                    .buttonStyle(.deckDark)
                    .keyboardShortcut(.defaultAction)
            }
            .font(Deck.monoSmall)
            .padding(.horizontal, gutter)
            .padding(.top, 4)
        }
        .frame(width: 880)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("format-sheet")
    }

    private var scope: String {
        let n = model.queue.queueItems.count
        return n > 1
            ? String(localized: "Applies to all \(n) files. To change one file only, select it and press EDIT.")
            : String(localized: "Applies to every file in the list. To change one file only, use EDIT.")
    }

    private func row(_ preset: Preset, on: Bool) -> some View {
        Button {
            model.queue.globalPresetID = preset.id
            model.queue.refreshAllSummaries()
        } label: {
            HStack(alignment: .center, spacing: 14) {
                PixelIcon(PixelIcons.preset(preset))
                VStack(alignment: .leading, spacing: 4) {
                    Text(preset.name.uppercased()).font(Deck.display(24)).lineLimit(1)
                    if !preset.summary.isEmpty {
                        Text(preset.summary)
                            .font(Deck.monoSmall)
                            .foregroundStyle(on ? Deck.onInverse.opacity(0.75) : Deck.inkSecondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(FormatChip.text(preset.settings))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .frame(width: 116, height: 24)
                    .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                    .background(on ? Color.white.opacity(0.14) : Deck.panel, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                Text(on ? "✓" : "")
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .frame(width: 16)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .foregroundStyle(on ? Deck.onInverse : Deck.ink)
            .background(on ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(preset.name). \(preset.summary)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// "MOV · HEVC": what a preset makes, in one chip.
enum FormatChip {
    static func text(_ s: EncodeSettings) -> String {
        switch s.kind {
        case .image, .frame: s.image.format.displayName
        case .animation: s.animation.format.displayName
        case .imageSequence: String(localized: "\(s.image.format.displayName) frames")
        case .pdf: "PDF"
        case .audio: "\(s.container.fileExtension.uppercased()) · \(s.audio.codec.displayName)"
        default: "\(s.container.fileExtension.uppercased()) · \(s.video.codec.shortName)"
        }
    }
}

private struct QualityChooser: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 4) {
            ForEach(QualityTier.allCases) { tier in
                let on = model.settings.qualityTier == tier
                Button {
                    model.settings.qualityTier = tier
                    model.queue.refreshAllSummaries()
                } label: {
                    Text(tier == .preset ? "AUTO" : tier.displayName.uppercased().replacingOccurrences(of: " FILE", with: ""))
                        .font(Deck.display(18))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                        .background(on ? Deck.inverse : Deck.panel, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .deckHelp(tier.detail)
                .accessibilityLabel(tier.displayName)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .accessibilityIdentifier("quality-level")
    }
}

/// Size chips plus a typed size.
struct TargetSizeChooser: View {
    @Environment(AppModel.self) private var model
    @State private var typed = ""
    /// Leaves out the explanation line (the FORMAT sheet's footer).
    var compact = false

    var body: some View {
        let current: Double = { if case .target(let mb) = model.queue.sizeMode { mb } else { model.queue.customTargetMB } }()
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(SizeMode.chips, id: \.self) { chip in
                    let on = chip == current
                    Button { set(chip) } label: {
                        Text("\(Int(chip))")
                            .font(Deck.display(22))
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                            .background(on ? Deck.inverse : Deck.panel, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(Int(chip)) megabytes")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            HStack(spacing: 8) {
                TextField("Other size", text: $typed)
                    .onSubmit(commit)
                    .frame(width: 120)
                Text("MB").font(Deck.display(22))
                Spacer()
                Button("Set", action: commit).disabled(Double(typed.replacingOccurrences(of: ",", with: ".")) == nil)
            }
            if !compact {
                Text("Transcode picks resolution, frame rate and bitrate to land just under this size.")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Deck.inkSecondary)
            }
        }
        .accessibilityIdentifier("target-size")
    }

    private func commit() {
        guard let mb = Double(typed.replacingOccurrences(of: ",", with: ".")), mb > 0 else { return }
        set(max(0.5, min(20_000, mb)))
        typed = ""
    }

    private func set(_ mb: Double) {
        model.queue.customTargetMB = mb
        model.queue.sizeMode = .target(mb)
        model.queue.refreshAllSummaries()
    }
}

/// Start the queue later, and what to do when it ends.
struct SchedulePanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissDeckPanel) private var dismiss
    @State private var date = Date().addingTimeInterval(3600)

    var body: some View {
        @Bindable var settings = model.settings
        DeckFloatChrome(width: 340) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Start converting at").deckCaption()
                HStack {
                    DeckStepper(value: Binding(
                        get: { date.timeIntervalSinceReferenceDate },
                        set: { date = Date(timeIntervalSinceReferenceDate: max(Date().timeIntervalSinceReferenceDate, $0)) }
                    ), range: Date().timeIntervalSinceReferenceDate...Date().addingTimeInterval(7 * 86_400).timeIntervalSinceReferenceDate,
                    step: 900, label: String(localized: "Start time"))
                    Spacer()
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(date.formatted(date: .omitted, time: .shortened)).font(Deck.display(40))
                        Text(date.formatted(.relative(presentation: .named))).font(.system(size: 11, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
                    }
                }
                Text("When everything is done").deckCaption()
                DeckPicker("When everything is done", selection: $settings.afterConversion) {
                    Text("NOTHING").tag(AppSettings.AfterConversion.nothing)
                    Text("REVEAL").tag(AppSettings.AfterConversion.revealInFinder)
                    Text("QUIT").tag(AppSettings.AfterConversion.quit)
                }
                .labelsHidden()
                .deckPickerStyle(.segmented)
                Toggle("Keep my Mac awake while converting", isOn: $settings.keepAwakeWhileConverting)
                    .font(.system(size: 13, design: .monospaced))
                HStack {
                    if model.queue.scheduledStart != nil {
                        Button("Clear") { model.queue.schedule(at: nil); dismiss() }
                    }
                    Spacer()
                    Button("Schedule") { model.queue.schedule(at: date); dismiss() }
                        .buttonStyle(.deckDark)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}

/// The deck version of the preset chooser, for Settings and onboarding.
struct PresetPicker: View {
    enum Target: Hashable { case toolbar, defaultPreset }

    @Environment(AppModel.self) private var model
    let target: Target
    var compact = false

    var body: some View {
        let selection = Binding<String>(
            get: { target == .toolbar ? model.queue.globalPresetID : model.settings.defaultPresetID },
            set: { id in
                if target == .defaultPreset { model.settings.defaultPresetID = id }
                model.queue.globalPresetID = id
                model.queue.refreshAllSummaries()
            }
        )
        DeckPicker("Preset", selection: selection) {
            ForEach(model.presets.groups, id: \.self) { group in
                Section(group.displayName) {
                    ForEach(model.presets.presets(in: group)) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                }
            }
        }
        .accessibilityIdentifier("preset-picker")
    }
}

// MARK: - Right panel

private struct QueueRightPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        Group {
            if model.settings.inspectorVisible, model.focusedItem != nil {
                InspectorPanel()
            } else if q.hasWork, let active = q.items.first(where: { $0.status == .running || $0.status == .paused || $0.status == .finalizing }) {
                ConvertingPanel(item: active)
            } else if let item = model.focusedItem {
                FileDetailPanel(item: item)
            } else if q.items.isEmpty {
                EmptyDropPanel()
            } else {
                Text("Select a file to see what it will become.")
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(Deck.inkSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.leading, Deck.Size.panelLeading)
        .padding(.trailing, Deck.Size.panelTrailing)
        .padding(.top, Deck.Size.screenTop + 4)
        .padding(.bottom, 22)
    }
}

/// The settings for one file (the old inspector), framed on the deck.
private struct InspectorPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("EDIT").font(Deck.display(56))
                Text((model.focusedItem?.displayName ?? "").uppercased())
                    .font(Deck.mono)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Done") { model.settings.inspectorVisible = false }
                    .keyboardShortcut(.cancelAction)
            }
            InspectorView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Before any file: how the three steps work, lined up with the steps on the left.
private struct EmptyDropPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("How it works").deckCaption()
                .padding(.bottom, 2)
            step(1, "plus-box", "Add files", "Drop videos, audio or images on the window or the Dock icon, or press ⌘O. Folders work too.")
            step(2, "sliders", "Pick a format", "Smart HEVC keeps the picture and roughly halves the file. Change it with FORMAT any time.")
            step(3, "folder", "Check where it saves, then convert",
                 "New files go next to the originals, named “… (Transcode)”. Originals are never touched.")
            HStack(spacing: 22) {
                Button("Choose folder…") { model.openPanel(folders: true) }
                    .buttonStyle(.deckLink)
                Button("What can Transcode convert?") { model.showCapabilities = true }
                    .buttonStyle(.deckLink)
            }
            .font(Deck.monoSmall)
            .padding(.top, 8)
            .padding(.leading, Self.textInset)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Starts level with "1 FILES" on the left.
        .padding(.top, QueueColumn.stepsTop - (Deck.Size.screenTop + 4) + 6) // + the "1" numeral's extra line height
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drop-zone")
    }

    /// Card padding + number column + icon + gaps: where each step's text starts.
    static let textInset: CGFloat = 18 + 20 + 12 + 24 + 12

    private func step(_ n: Int, _ icon: String, _ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Number, icon and title share one line, centred on each other.
            HStack(alignment: .center, spacing: 12) {
                Text("\(n)").font(Deck.display(24)).frame(width: 20, alignment: .leading)
                PixelIcon(icon)
                Text(title).font(.system(size: 14, weight: .semibold, design: .monospaced))
                Spacer(minLength: 0)
            }
            Text(text).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20 + 12 + 24 + 12)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(Deck.panel.opacity(0.55), in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The selected file: a frame, what goes in, what comes out.
private struct FileDetailPanel: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Selected · \(item.displayName)").deckCaption().lineLimit(1)
                Spacer()
                Text("↑↓ to move · space to preview").font(Deck.monoSmall).foregroundStyle(Deck.inkSecondary)
            }
            JobThumbnail(item: item)
                .frame(height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if let d = item.info?.duration, d > 0 { chip(formatDuration(d)) }
                }
                .overlay(alignment: .topTrailing) { chip("SOURCE") }
            HStack(alignment: .top, spacing: 12) {
                infoBox(title: "Now", icon: "file-text", rows: inRows, dark: false)
                infoBox(title: item.result != nil ? "Result" : "After converting", icon: item.result != nil ? "check" : "sparkles",
                        rows: outRows, dark: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            newFileBox
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                wide("Edit file… ⌘I") {
                    model.queue.selection = [item.id]
                    model.settings.inspectorVisible = true
                }
                if let url = item.result?.outputURL {
                    wide("Open") { NSWorkspace.shared.open(url) }
                    wide("Compare") { model.compareItem = item }
                } else {
                    wide("Preview") { model.showPreview = true }
                        .disabled((item.info?.kind ?? item.kind) != .video)
                }
                wide("Remove ⌫") { model.queue.remove([item.id], undoManager: NSApp.keyWindow?.undoManager) }
            }
            .disabled(item.status.isActive)
        }
    }

    /// NEW FILE: the full place and name, so nobody has to guess where it went.
    @ViewBuilder private var newFileBox: some View {
        let line: String? = {
            if let url = item.result?.outputURL {
                return "\((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)/\(url.lastPathComponent)"
            }
            guard let p = model.queue.outputPreview(item), !item.isUnsupported else { return nil }
            let folder = (item.primaryURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            switch model.settings.outputRule {
            case .sameFolder: return "\(folder)/\(p.fileName)"
            case .replaceOriginal: return String(localized: "\(folder)/\(p.fileName) (replaces the original)")
            case .ask: return String(localized: "\(p.fileName) · folder chosen when you convert")
            case .fixedFolder:
                let f = model.settings.fixedFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "—"
                return "\(f)/\(p.fileName)"
            }
        }()
        if let line {
            HStack(spacing: 12) {
            PixelIcon("save").foregroundStyle(Deck.inkSecondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.result != nil ? "Saved as" : "New file").deckCaption()
                Text(line).font(.system(size: 12, weight: .medium, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous).strokeBorder(Deck.hairline))
        }
    }

    private func wide(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(DeckButtonStyle(kind: .panel, height: 38))
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(Deck.monoSmall)
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
            .padding(12)
    }

    private func infoBox(title: String, icon: String, rows: [(String, String)], dark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                PixelIcon(icon, size: 12)
                Text(title).font(Deck.caption).tracking(1.1).textCase(.uppercase)
            }
            .opacity(0.7)
            // Indexed: several rows share an empty label, and keying on the label repeated one row (3.0.0 bug).
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(row.0).opacity(0.7)
                    Spacer(minLength: 8)
                    Text(row.1).lineLimit(1)
                }
                .font(.system(size: 12, design: .monospaced))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(dark ? Deck.onInverse : Deck.ink)
        .background(dark ? Deck.inverse : Deck.panel, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
    }

    private var inRows: [(String, String)] {
        guard let info = item.info else { return [("File", item.isAnalyzing ? String(localized: "reading…") : "—")] }
        var rows: [(String, String)] = [("Container", info.url.pathExtension.uppercased())]
        if let v = info.primaryVideo {
            rows.append(("Video", "\(v.codec?.shortName ?? v.codecFourCC.uppercased())\(v.bitDepth > 8 ? " \(v.bitDepth)-bit" : "")\(v.hdr.isHDR ? " HDR" : "")"))
            rows.append(("Size", "\(v.displayWidth)×\(v.displayHeight)"))
            if v.nominalFrameRate > 0 { rows.append(("Frame rate", String(format: "%.2f", v.nominalFrameRate))) }
        }
        if let a = info.audio.first {
            rows.append(("Audio", "\(a.codecName) \(a.channels == 6 ? "5.1" : (a.channels == 1 ? "mono" : "2.0"))"))
        }
        if let i = info.image { rows.append(("Image", "\(i.width)×\(i.height)")) }
        if info.duration > 0 { rows.append(("Length", formatDuration(info.duration))) }
        if info.fileSize > 0 { rows.append(("File", formatBytes(info.fileSize))) }
        return rows
    }

    private var outRows: [(String, String)] {
        if let r = item.result {
            var rows: [(String, String)] = [("File", formatBytes(r.outputBytes))]
            if let inBytes = item.info?.fileSize, inBytes > 0 {
                let change = Int(((1 - Double(r.outputBytes) / Double(inBytes)) * 100).rounded())
                rows.append(("Change", change >= 0 ? String(localized: "\(change)% smaller") : String(localized: "\(-change)% larger")))
            }
            for (i, part) in r.summary.components(separatedBy: " · ").prefix(4).enumerated() {
                rows.append((i == 0 ? "Made" : "", part))
            }
            if r.averageFPS > 0 { rows.append(("Speed", String(format: "%.0f fps", r.averageFPS))) }
            return rows
        }
        let preset = model.queue.effectivePreset(item)
        var rows: [(String, String)] = [("Format", item.customSettings != nil ? String(localized: "Edited") : (preset?.name ?? "—"))]
        if let plan = item.planSummary {
            for (i, part) in plan.components(separatedBy: " · ").prefix(5).enumerated() {
                rows.append((i == 0 ? "Plan" : "", part))
            }
        }
        return rows
    }
}

/// While converting: time left, the disc, the live controls.
private struct ConvertingPanel: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(timeLeft)
                .font(Deck.display(58))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(.numericText())
            HStack(spacing: 10) {
                Text("ENC").font(.system(size: 18, design: .monospaced)).foregroundStyle(Deck.red)
                Text(item.displayName)
                    .font(.system(size: 15, design: .monospaced))
                    .lineLimit(1)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .foregroundStyle(Deck.onInverse)
                    .background(Deck.inverse, in: RoundedRectangle(cornerRadius: 4))
                Spacer(minLength: 8)
                Text(stats).font(Deck.monoSmall).lineLimit(1)
            }
            Spacer(minLength: 0)
            ProgressDisc(value: item.fractionComplete, paused: item.status == .paused)
                .frame(width: 280, height: 280)
                .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button("LIVE A/B") { model.showPreview = true }
                    .disabled((item.info?.kind ?? item.kind) != .video)
                Button("SKIP FILE") { Task { await model.queue.cancel(item.id) } }
                Spacer()
                Toggle("KEEP COOL", isOn: Binding(get: { model.settings.coolDownWhenHot }, set: { model.settings.coolDownWhenHot = $0 }))
                    .fixedSize()
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
            }
            .buttonStyle(DeckButtonStyle(kind: .dark, height: 32))
            .padding(8)
            .background(Deck.inverse.opacity(0.9), in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
            .environment(\.colorScheme, .dark)
        }
    }

    private var timeLeft: String {
        guard let eta = item.progress?.etaSeconds, eta.isFinite, eta > 0 else {
            return "\(Int((item.fractionComplete * 100).rounded()))%"
        }
        let s = Int(eta.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? "\(h)h\(String(format: "%02d", m))m" : "\(m)m\(String(format: "%02d", sec))s"
    }

    private var stats: String {
        guard let p = item.progress else { return "" }
        var parts: [String] = []
        if p.framesPerSecond > 0 { parts.append("\(Int(p.framesPerSecond)) fps") }
        if p.bytesWritten > 0 { parts.append(formatBytes(p.bytesWritten)) }
        if p.passCount > 1 { parts.append("pass \(p.pass) of \(p.passCount)") }
        return parts.joined(separator: " · ")
    }
}

/// The record-player disc: the light sweep is how far the file has got.
private struct ProgressDisc: View {
    var value: Double
    var paused: Bool

    var body: some View {
        ZStack {
            Circle().fill(Deck.panel.opacity(0.7))
            PieSlice(value: value).fill(Deck.keyDown)
            Rectangle()
                .fill(Deck.inkSecondary)
                .frame(width: 1, height: 138)
                .offset(y: -69)
                .rotationEffect(.degrees(360 * value))
            Circle().fill(Deck.body).frame(width: 60, height: 60)
            if paused {
                Text("PAUSED").font(Deck.display(26)).offset(y: 70)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Text("\(Int((value * 100).rounded()))%").font(Deck.display(40)).offset(x: 20, y: 6)
        }
        .animation(.smooth(duration: 0.3), value: value)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(Text(value, format: .percent.precision(.fractionLength(0))))
    }

    /// The swept area.
    private struct PieSlice: nonisolated Shape {
        var value: Double
        var animatableData: Double {
            get { value }
            set { value = newValue }
        }

        nonisolated func path(in rect: CGRect) -> Path {
            let c = CGPoint(x: rect.midX, y: rect.midY)
            var p = Path()
            p.move(to: c)
            p.addArc(center: c, radius: min(rect.width, rect.height) / 2,
                     startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * max(0, min(1, value))), clockwise: false)
            p.closeSubpath()
            return p
        }
    }
}

// MARK: - Shared bits

struct JobThumbnail: View {
    let item: JobItem
    var showsUnsupportedSymbol = true

    var body: some View {
        ZStack {
            Rectangle().fill(Deck.panel)
            if let cg = item.thumbnail {
                Image(decorative: cg, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Text(placeholder).font(Deck.display(30)).foregroundStyle(Deck.inkTertiary)
            }
        }
        .clipped()
        .animation(.easeOut(duration: 0.2), value: item.thumbnail != nil)
    }

    private var placeholder: String {
        if item.isUnsupported { return showsUnsupportedSymbol ? String(localized: "CAN'T OPEN") : "" }
        switch item.info?.kind ?? item.kind {
        case .video: return "VIDEO"
        case .audio: return "AUDIO"
        case .image: return "IMAGE"
        case .unsupported: return "?"
        }
    }
}

/// Right-click menu on a file. Stays a native menu by the owner's choice.
struct JobContextMenu: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        if item.status.canConvert && !item.isUnsupported {
            Button("Convert") { Task { await model.queue.convert([item.id]) } }
        }
        if item.status == .failed {
            Button("Retry") { Task { await model.queue.retry(item.id, software: false) } }
            if item.failure?.suggestsSoftwareRetry == true {
                Button("Retry with Software Encoder") { Task { await model.queue.retry(item.id, software: true) } }
            }
        }
        if let url = item.result?.outputURL {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Compare Before and After") { model.compareItem = item }
        }
        Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting(item.sources) }
        Button("Settings for This File") {
            model.queue.selection = [item.id]
            model.settings.inspectorVisible = true
        }
        if item.isUnsupported {
            Button("Why Can't This Be Converted?") { model.unsupportedItem = item }
        }
        Divider()
        if model.queue.selectedItems.filter({ ($0.info?.kind ?? $0.kind) == .video }).count > 1 {
            Button("Merge Selected into One") { model.queue.mergeSelected() }
        }
        if model.queue.selectedItems.contains(where: { ($0.info?.kind ?? $0.kind) == .image }) {
            Button("Stitch Selected into PDF") { model.queue.stitchSelectedIntoPDF() }
        }
        Button("Save Settings as Preset…") {
            if let s = model.queue.effectiveSettings(item), let base = model.queue.effectivePreset(item) {
                var p = base.duplicatedForEditing(named: "\(base.name) (mine)")
                p.settings = s
                model.presets.add(p)
            }
        }
        Divider()
        Button("Remove", role: .destructive) { model.queue.remove([item.id]) }
    }
}
