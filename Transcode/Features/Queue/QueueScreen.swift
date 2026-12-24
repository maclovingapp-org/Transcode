import AppKit
import SwiftUI
import TranscodeCore

/// The Queue: the top bar, the files, and the side panel with details and per-file settings.
struct QueueScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            QueueTopBar()
            HStack(spacing: 0) {
                QueueContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.settings.inspectorVisible {
                    SidePanel { QueueSidePanel() }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("inspector")
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .animation(.smooth(duration: 0.25), value: model.settings.inspectorVisible)
    }
}

// MARK: - Top bar

private struct QueueTopBar: View {
    @Environment(AppModel.self) private var model
    @State private var scheduleOpen = false

    var body: some View {
        let q = model.queue
        TopBar {
            BarTitle(title: "Queue", subtitle: subtitle)
            Spacer(minLength: 8)
            if !q.hasWork && !q.readyItems.isEmpty {
                BarGroup {
                    BarIconButton(title: "Convert Later", symbol: q.scheduledStart == nil ? "clock" : "clock.badge.checkmark",
                                  help: "Start converting at a time you choose") { scheduleOpen.toggle() }
                        .popover(isPresented: $scheduleOpen, arrowEdge: .bottom) { SchedulePopover() }
                }
            }
            // Neither can change during a conversion, so they make room for Pause and Stop.
            if !q.hasWork {
                FormatButton()
                SaveToMenu()
            }
            PrimaryAction()
            BarGroup {
                BarIconButton(title: model.settings.inspectorVisible ? "Hide Side Panel" : "Show Side Panel", symbol: "sidebar.right",
                              help: "Show or hide file details and settings (⌘I)") {
                    model.settings.inspectorVisible.toggle()
                }
                .accessibilityIdentifier("toggle-inspector")
            }
        }
    }

    private var subtitle: String {
        let q = model.queue
        if q.queueScreenItems.isEmpty { return String(localized: "Add files to start") }
        if q.hasWork { return q.workSummary }
        let ready = q.readyItems
        if ready.isEmpty {
            let done = q.sessionFinishedItems
            guard !done.isEmpty else { return String(localized: "Nothing to convert") }
            let inBytes = done.compactMap { $0.info?.fileSize }.reduce(0, +)
            let outBytes = done.compactMap { $0.result?.outputBytes }.reduce(0, +)
            let n = done.count == 1 ? String(localized: "1 file converted") : String(localized: "\(done.count) files converted")
            return inBytes > 0 ? "\(n) · \(formatBytes(inBytes)) → \(formatBytes(outBytes))" : n
        }
        let bytes = ready.compactMap { $0.info?.fileSize }.reduce(0, +)
        var text = ready.count == 1 ? String(localized: "1 file ready") : String(localized: "\(ready.count) files ready")
        if bytes > 0 { text += " · \(formatBytes(bytes))" }
        let bad = q.queueScreenItems.filter(\.isUnsupported).count
        if bad > 0 { text += " · " + (bad == 1 ? String(localized: "1 can't be opened") : String(localized: "\(bad) can't be opened")) }
        return text
    }
}

/// The format every file uses, as a capsule. Opens the format sheet.
struct FormatButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let preset = model.queue.globalPreset
        BarGroup {
            Button { model.showFormatSheet = true } label: {
                ViewThatFits(in: .horizontal) {
                    label(preset, detail: true)
                    label(preset, detail: false)
                    Image(systemName: preset.map(PresetSymbols.preset) ?? "film")
                }
            }
            .buttonStyle(BarButtonStyle())
            .help("The format for all files (⌘P). To change one file only, use Edit in the side panel.")
            .accessibilityLabel("Format for all files: \(preset?.name ?? "")")
            .accessibilityIdentifier("key-format")
        }
        .disabled(model.queue.hasWork)
    }

    private func label(_ preset: Preset?, detail: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: preset.map(PresetSymbols.preset) ?? "film")
            Text(preset?.name ?? String(localized: "Choose a Format"))
            if detail, let aim = aimText {
                Text(aim).foregroundStyle(.secondary)
            }
            BarChevron()
        }
        .lineLimit(1)
        .fixedSize()
    }

    /// "· Under 25 MB" or "· High": shown only when it isn't the automatic default.
    private var aimText: String? {
        switch model.queue.sizeMode {
        case .target(let mb): return "· " + SizeText.limit(mb)
        case .quality:
            let t = model.settings.qualityTier
            return t == .preset ? nil : "· \(t.displayName)"
        }
    }
}

/// Where converted files go: a menu of the four choices, as a capsule.
struct SaveToMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.settings
        BarGroup {
            Menu {
                Picker("Save Converted Files", selection: Binding(get: { s.outputRule }, set: choose)) {
                    ForEach([OutputRule.sameFolder, .fixedFolder, .ask, .replaceOriginal], id: \.self) { rule in
                        Label(SaveToChoice.title(rule), systemImage: SaveToChoice.symbol(rule)).tag(rule)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                if let path = s.fixedFolderPath {
                    Button("Change Folder (\((path as NSString).lastPathComponent))…") { Task { await pickFolder() } }
                } else {
                    Button("Choose a Folder…") { Task { await pickFolder() } }
                }
                Button("File Name: \(NamingTemplate.render(s.namingTemplate, .init(name: String(localized: "Name"), preset: "Preset")))…") {
                    SettingsView.show(model, pane: .general)
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Image(systemName: SaveToChoice.symbol(s.outputRule))
                        Text(SaveToChoice.short(s))
                        BarChevron()
                    }
                    .lineLimit(1)
                    .fixedSize()
                    Image(systemName: SaveToChoice.symbol(s.outputRule))
                }
            }
            .menuStyle(.button)
            .buttonStyle(BarButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Where converted files are saved")
            .accessibilityLabel("Save to: \(SaveToChoice.title(s.outputRule))")
            .accessibilityIdentifier("save-to")
        }
        .disabled(model.queue.hasWork)
    }

    private func choose(_ rule: OutputRule) {
        if rule == .fixedFolder, model.settings.fixedFolderBookmark == nil {
            Task { await pickFolder() }
        } else {
            model.settings.outputRule = rule
            model.queue.refreshAllSummaries()
        }
    }

    private func pickFolder() async {
        if let url = await model.folders.chooseFolder(message: String(localized: "Choose where converted files go.")) {
            model.settings.fixedFolderBookmark = FolderAccess.fileBookmark(url)
            model.settings.fixedFolderPath = url.path
            model.settings.outputRule = .fixedFolder
            model.queue.refreshAllSummaries()
        }
    }
}

/// The screen's one main action: Convert, then Pause and Stop while converting, then Show in Finder.
private struct PrimaryAction: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        let ready = q.readyItems.count + q.queueScreenItems.filter { $0.status == .failed || $0.status == .cancelled }.count
        let finished = q.sessionFinishedItems.compactMap { $0.result?.outputURL }
        if q.hasWork {
            BarGroup {
                Button { Task { q.isPaused ? await q.resumeAll() : await q.pauseAll() } } label: {
                    Label(q.isPaused ? "Resume" : "Pause", systemImage: q.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(BarButtonStyle())
                .help(q.isPaused ? "Resume all (⌥⌘R)" : "Pause all (⌥⌘P)")
                Button {
                    model.alert = AppAlert(
                        title: String(localized: "Stop converting?"),
                        message: String(localized: "Files being converted go back to the queue. Nothing half-made is kept."),
                        confirm: String(localized: "Stop"), cancel: String(localized: "Keep Converting"), destructive: true
                    ) { Task { await q.cancelAll() } }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(BarButtonStyle())
                .help("Stop all conversions")
                .accessibilityIdentifier("stop-all")
            }
            .labelStyle(.titleAndIcon)
            .fixedSize()
        } else if ready == 0 && !finished.isEmpty {
            Button { NSWorkspace.shared.activateFileViewerSelecting(finished) } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            .buttonStyle(MainActionStyle())
            .help("Shows the new files in Finder")
            .accessibilityIdentifier("show-in-finder")
        } else {
            Button { Task { await q.convertAll() } } label: {
                Label(convertTitle(ready), systemImage: "arrow.trianglehead.2.clockwise")
            }
            .buttonStyle(MainActionStyle(fill: Studio.green))
            .disabled(ready == 0)
            .help(ready == 0 ? "Add files first" : "Convert every file in the queue (⇧⌘↩)")
            .accessibilityIdentifier("convert-all")
        }
    }

    private func convertTitle(_ n: Int) -> String {
        switch n {
        case 0: String(localized: "Convert")
        case 1: String(localized: "Convert 1 File")
        default: String(localized: "Convert \(n) Files")
        }
    }
}

/// Start the queue later, and what to do when it ends.
private struct SchedulePopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date().addingTimeInterval(3600)

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 14) {
            Text("Convert Later").font(.headline)
            DatePicker("Start at", selection: $date, in: Date()..., displayedComponents: [.date, .hourAndMinute])
            Picker("When everything is done", selection: $settings.afterConversion) {
                Text("Do nothing").tag(AppSettings.AfterConversion.nothing)
                Text("Show in Finder").tag(AppSettings.AfterConversion.revealInFinder)
                Text("Quit Transcode").tag(AppSettings.AfterConversion.quit)
            }
            Toggle("Keep my Mac awake while converting", isOn: $settings.keepAwakeWhileConverting)
            HStack {
                if model.queue.scheduledStart != nil {
                    Button("Cancel Schedule") { model.queue.schedule(at: nil); dismiss() }
                }
                Spacer()
                Button("Schedule") { model.queue.schedule(at: date); dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}

// MARK: - Content

private struct QueueContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let items = model.queue.queueScreenItems
        VStack(spacing: 0) {
            Notices()
            if items.isEmpty {
                EmptyQueue()
            } else {
                JobCollection(items: items)
            }
        }
    }
}

/// Calm notices above the list: running cooler, an update, a scheduled start.
private struct Notices: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 6) {
            if model.isRunningCool {
                notice("thermometer.medium", tint: .orange, "Your Mac is warm, so Transcode is converting one file at a time.")
            }
            if let v = model.updater.availableVersion {
                notice("arrow.down.circle", tint: Studio.accent,
                       model.updater.installWaitingForQueue ? "Transcode \(v) installs when the queue finishes." : "Transcode \(v) is available.") {
                    Button("Update") { model.updater.checkForUpdates() }
                }
            }
            if let when = model.queue.scheduledStart {
                notice("clock", tint: .secondary, "Converting starts \(when.formatted(.relative(presentation: .named))).") {
                    Button("Cancel") { model.queue.schedule(at: nil) }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, hasNotices ? 10 : 0)
    }

    private var hasNotices: Bool { model.isRunningCool || model.updater.availableVersion != nil || model.queue.scheduledStart != nil }

    private func notice(_ symbol: String, tint: Color, _ text: String) -> some View {
        notice(symbol, tint: tint, text) { EmptyView() }
    }

    private func notice<A: View>(_ symbol: String, tint: Color, _ text: String, @ViewBuilder action: () -> A) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 18)
            Text(text).lineLimit(2)
            Spacer(minLength: 8)
            action().controlSize(.small)
        }
        .font(.body)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Studio.hover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Before any file: one big place to drop or click, and the three steps in plain words.
private struct EmptyQueue: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Button { model.openPanel() } label: {
                    let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                    VStack(spacing: 10) {
                        Image(systemName: "square.and.arrow.down.on.square")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(Studio.accent)
                            .symbolEffect(.bounce, value: hovering)
                        Text("Drop videos, audio or photos here")
                            .font(.title3.weight(.semibold))
                        Text("or click to choose files. Folders work too.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 210)
                    .background(shape.fill(hovering ? Studio.hover : Studio.well))
                    .overlay(shape.strokeBorder(hovering ? Studio.accent : Color.white.opacity(0.25),
                                                style: StrokeStyle(lineWidth: 1.5, dash: [7, 5])))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.15), value: hovering)
                .accessibilityLabel("Choose files")
                .accessibilityHint("Opens a file picker. You can also drop files on the window.")
                .accessibilityIdentifier("choose-files")

                VStack(spacing: 0) {
                    StepRow(number: 1, title: "Add files", text: String(localized: "Drop them here or on the Dock icon, or press ⌘O.")) {
                        Button("Choose a Folder…") { model.openPanel(folders: true) }
                    }
                    StepDivider()
                    StepRow(number: 2, title: "Choose a format", text: formatText) {
                        Button("Change…") { model.showFormatSheet = true }
                    }
                    .help(model.queue.globalPreset?.summary ?? "")
                    StepDivider()
                    StepRow(number: 3, title: "Convert", text: saveText) { EmptyView() }
                }
                .background(Color.cardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button { model.showCapabilities = true } label: {
                    Label("What can Transcode convert?", systemImage: "questionmark.circle")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Studio.accent)
            }
            .frame(maxWidth: 720)
            .padding(.horizontal, 24)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drop-zone")
    }

    private var formatText: String {
        guard let p = model.queue.globalPreset else { return String(localized: "Pick what the new files should be.") }
        return "\(p.name) · \(FormatChip.text(p.settings))"
    }

    private var saveText: String {
        switch model.settings.outputRule {
        case .sameFolder: String(localized: "Saves next to the originals, which stay as they are.")
        case .fixedFolder: String(localized: "Saves in \(model.settings.fixedFolderPath.map { FileManager.default.displayName(atPath: $0) } ?? "your folder"). The originals stay as they are.")
        case .ask: String(localized: "You choose a folder when you press Convert.")
        case .replaceOriginal: String(localized: "Replaces the originals, which go to the Trash.")
        }
    }
}

/// One numbered step: what to do, how it's set now, and the control that changes it.
private struct StepRow<Action: View>: View {
    let number: Int
    let title: LocalizedStringKey
    let text: String
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: StepMetrics.gap) {
            Text("\(number)")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: StepMetrics.badge, height: StepMetrics.badge)
                .background(Circle().fill(Studio.blue))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action
                .buttonStyle(SlotButtonStyle())
                .fixedSize()
        }
        .padding(.horizontal, StepMetrics.inset)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}

private enum StepMetrics {
    static let badge: CGFloat = 26
    static let gap: CGFloat = 14
    static let inset: CGFloat = 16
}

/// A hairline that starts where the steps' text does.
private struct StepDivider: View {
    var body: some View {
        Studio.hairline
            .frame(height: 1)
            .padding(.leading, StepMetrics.inset + StepMetrics.badge + StepMetrics.gap)
    }
}

// MARK: - Files

/// The files as a list or a grid (View › As List / As Grid), with keyboard selection.
private struct JobCollection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let items: [JobItem]
    @State private var anchorID: JobID?
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            Group {
                if model.settings.gridLayout {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 280), spacing: 12, alignment: .top)], spacing: 12) {
                        ForEach(items) { item in
                            cell(item) { JobGridCard(item: item, selected: model.queue.selection.contains(item.id)) }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                } else {
                    LazyVStack(spacing: 1) {
                        ForEach(items) { item in
                            cell(item) { JobRow(item: item, selected: model.queue.selection.contains(item.id)) }
                        }
                    }
                    .background(Studio.gap)
                    .overlay(alignment: .bottom) { Studio.gap.frame(height: 1).offset(y: 1) }
                }
            }
            .padding(.bottom, 14)
            .animation(Motion.layout(reduceMotion), value: items.map(\.id))
        }
        .background {
            // Clicking empty space clears the selection.
            Color.clear.contentShape(Rectangle()).onTapGesture { model.queue.selection.removeAll(); focused = true }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onDeleteCommand { removeSelection() }
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in removeSelection(); return .handled }
        .onKeyPress(.downArrow) { move(model.settings.gridLayout ? columnsGuess : 1); return .handled }
        .onKeyPress(.upArrow) { move(model.settings.gridLayout ? -columnsGuess : -1); return .handled }
        .onKeyPress(.rightArrow) { if model.settings.gridLayout { move(1); return .handled }; return .ignored }
        .onKeyPress(.leftArrow) { if model.settings.gridLayout { move(-1); return .handled }; return .ignored }
        .onKeyPress(.space) { if model.focusedItem != nil { model.showPreview.toggle() }; return .handled }
        .onKeyPress(.return) {
            if let item = model.focusedItem { open(item) }
            return .handled
        }
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.queue.selection = Set(items.map(\.id)) }
    }

    /// A rough column count for ↑/↓ in the grid.
    private var columnsGuess: Int { 3 }

    private func cell<C: View>(_ item: JobItem, @ViewBuilder content: () -> C) -> some View {
        content()
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { model.queue.selection = [item.id]; open(item) }
            .onTapGesture { select(item); focused = true }
            .draggable(item.id.uuidString) {
                Label(item.displayName, systemImage: PresetSymbols.kind(item.info?.kind ?? item.kind))
                    .padding(8)
                    .background(Studio.selected, in: Capsule())
            }
            .dropDestination(for: String.self) { ids, _ in
                guard let raw = ids.first, let id = UUID(uuidString: raw), id != item.id else { return false }
                withAnimation(Motion.layout(reduceMotion)) { model.queue.move(id, before: item.id) }
                return true
            }
            .contextMenu { JobContextMenu(item: item) }
    }

    private func open(_ item: JobItem) {
        if let url = item.result?.outputURL { NSWorkspace.shared.open(url) }
        else if item.isUnsupported { model.unsupportedItem = item }
        else { model.showPreview = true }
    }

    private func select(_ item: JobItem) {
        let flags = NSEvent.modifierFlags
        var sel = model.queue.selection
        if flags.contains(.shift), let anchor = anchorID,
           let a = items.firstIndex(where: { $0.id == anchor }), let b = items.firstIndex(where: { $0.id == item.id }) {
            sel = Set(items[min(a, b)...max(a, b)].map(\.id))
        } else if flags.contains(.command) {
            if sel.contains(item.id) { sel.remove(item.id) } else { sel.insert(item.id) }
            anchorID = item.id
        } else {
            sel = [item.id]
            anchorID = item.id
        }
        model.queue.selection = sel
    }

    private func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        let current = items.firstIndex { model.queue.selection.contains($0.id) } ?? (delta > 0 ? -1 : items.count)
        let next = max(0, min(items.count - 1, current + delta))
        model.queue.selection = [items[next].id]
        anchorID = items[next].id
    }

    private func removeSelection() {
        let ids = model.queue.selection.filter { id in !(items.first { $0.id == id }?.status.isActive ?? true) }
        guard !ids.isEmpty else { return }
        model.queue.remove(ids, undoManager: NSApp.keyWindow?.undoManager)
    }
}

/// One file in the list: what it is now, what it becomes, where it saves, and how it's going.
struct JobRow: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            JobThumbnail(item: item)
                .frame(width: 76, height: 43)
                .modifier(KindFrame(item: item, selected: selected, radius: 5, hugs: true))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.customSettings != nil || item.presetID != nil {
                        Text("Edited")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .background(Capsule().fill(Studio.miniButton))
                            .help("This file has its own settings")
                    }
                }
                JobLines(item: item)
            }
            Spacer(minLength: 8)
            JobStatus(item: item)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(selected ? Studio.selected : (hovering ? Studio.hover : Studio.pane))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityIdentifier("job-card")
    }
}

/// One file as a card in the grid.
private struct JobGridCard: View {
    let item: JobItem
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            JobThumbnail(item: item)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    if let d = item.info?.duration, d > 0 { Badge(text: formatDuration(d)).padding(6) }
                }
                .modifier(KindFrame(item: item, selected: selected, radius: 5))
            HStack(alignment: .firstTextBaseline) {
                Text(item.displayName).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                JobStatus(item: item, compact: true)
            }
            JobLines(item: item, compact: true)
        }
        .padding(10)
        .background(shape.fill(selected ? Studio.selected : Color.cardFill))
        .overlay(shape.strokeBorder(selected ? Color.white.opacity(0.3) : (hovering ? Color.cardStrokeHover : Color.cardStroke)))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityIdentifier("job-card")
    }
}

/// The two or three lines under a file's name.
private struct JobLines: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let detail = detail {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(detail.text)
                        .foregroundStyle(detail.tint)
                        .lineLimit(compact && item.status == .failed ? 2 : 1)
                    if item.status.isActive {
                        Spacer(minLength: 0)
                        Text(item.fractionComplete, format: .percent.precision(.fractionLength(0)))
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                }
            }
            // The only progress bar in the window. It takes the place of the destination line, so rows keep their height.
            if item.status.isActive {
                ProgressLine(value: item.fractionComplete, tint: item.status == .paused ? Studio.goldText : Studio.greenText)
                    .padding(.vertical, 5)
            } else if let destination {
                Label {
                    Text(destination).lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: item.result != nil ? "folder" : "arrow.turn.down.right")
                }
                .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }

    private var detail: (text: String, tint: Color)? {
        switch item.status {
        case .done:
            guard let r = item.result else { return nil }
            if let inBytes = item.info?.fileSize, inBytes > 0 {
                return ("\(formatBytes(inBytes)) → \(formatBytes(r.outputBytes)) · \(SizeText.change(from: inBytes, to: r.outputBytes))", .secondary)
            }
            return (r.summary, .secondary)
        case .failed:
            return (item.failure?.message ?? String(localized: "Something went wrong."), .red)
        case .waitingForFolder:
            return (String(localized: "Waiting for your OK to save in this folder"), .orange)
        case .running, .paused, .finalizing:
            guard let p = item.progress else { return (String(localized: "Starting…"), .secondary) }
            var parts: [String] = []
            if item.status == .paused { parts.append(String(localized: "Paused")) }
            if let eta = formatETA(p.etaSeconds) { parts.append(eta) }
            return (parts.isEmpty ? String(localized: "Working…") : parts.joined(separator: " · "), .secondary)
        case .ready where item.isUnsupported:
            return (item.info?.unsupportedReason?.message ?? String(localized: "macOS can't open this file."), .orange)
        default:
            let now = sourceLine
            // Cards stay one line deep so a row of them lines up; the side panel says what the file becomes.
            if compact, !now.isEmpty { return (now, .secondary) }
            if let plan = item.planSummary, !plan.isEmpty {
                return (now.isEmpty ? "→ \(plan)" : "\(now)  →  \(plan)", .secondary)
            }
            return now.isEmpty ? (item.isAnalyzing ? (String(localized: "Reading the file…"), .secondary) : nil) : (now, .secondary)
        }
    }

    /// "3840×2160 · H.264 · 1.24 GB · 18:42": what the file is now.
    private var sourceLine: String {
        guard let info = item.info else { return "" }
        var parts: [String] = []
        if let v = info.primaryVideo {
            parts.append("\(v.displayWidth)×\(v.displayHeight)")
            parts.append(v.codec?.shortName ?? v.codecFourCC.uppercased())
        } else if let a = info.audio.first {
            parts.append(a.codecName)
        } else if let i = info.image {
            parts.append("\(i.width)×\(i.height)")
        }
        if info.fileSize > 0 { parts.append(formatBytes(info.fileSize)) }
        if info.duration > 0, !compact { parts.append(formatDuration(info.duration)) }
        return parts.joined(separator: " · ")
    }

    /// "Desktop › Clip (Transcode).mov": where the new file lands, or where it landed.
    private var destination: String? {
        if let url = item.result?.outputURL {
            let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
            return "\(folder) › \(url.lastPathComponent)"
        }
        guard !item.isUnsupported, item.status != .failed, let p = model.queue.outputPreview(item) else { return nil }
        guard let folder = p.folder else { return String(localized: "\(p.fileName) · you choose the folder") }
        return p.replacesOriginal ? String(localized: "\(folder) › \(p.fileName) · replaces the original") : "\(folder) › \(p.fileName)"
    }
}

/// A file's state at the end of its row.
private struct JobStatus: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    var compact = false

    var body: some View {
        switch item.status {
        case .ready:
            if item.isUnsupported {
                if compact { pill("Can't open", .orange) } else {
                    Button("Why?") { model.unsupportedItem = item }
                        .controlSize(.small)
                        .help("Why this file can't be converted")
                }
            } else if item.isAnalyzing {
                if let p = item.prepareProgress { text("\(Int(p * 100))%") } else { ProgressView().controlSize(.small) }
            } else {
                // On a card the name needs the room, and the top bar already counts what's ready.
                if !compact { text(String(localized: "Ready")) }
            }
        case .queued, .analyzing: text(String(localized: "Waiting"))
        // Shown on the line above the bar.
        case .running, .finalizing, .paused: EmptyView()
        case .waitingForFolder: pill("Needs OK", .orange)
        case .done:
            Label("Done", systemImage: "checkmark.circle.fill")
                .labelStyle(.iconOnly)
                .foregroundStyle(.green)
                .font(.system(size: 16))
                .accessibilityLabel("Done")
        case .failed:
            if compact { pill("Failed", .red) } else {
                Button("Retry") { Task { await model.queue.retry(item.id, software: false) } }
                    .controlSize(.small)
            }
        case .cancelled: text(String(localized: "Stopped"))
        }
    }

    private func text(_ s: String) -> some View {
        Text(s).font(.subheadline).foregroundStyle(.secondary)
    }

    private func pill(_ s: LocalizedStringKey, _ tint: Color) -> some View {
        Text(s)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.14)))
    }
}

/// Frames a picture like a region on a timeline: a coloured block with a bar on top, green for video,
/// blue for audio, purple for pictures. The bar turns pale while the file is selected.
struct KindFrame: ViewModifier {
    let item: JobItem
    var selected = false
    var radius: CGFloat = 6
    /// Keeps to a picture of fixed width instead of filling the column.
    var hugs = false

    static func colors(_ item: JobItem) -> Studio.KindColors {
        if item.isUnsupported { return Studio.unknownKind }
        switch item.info?.kind ?? item.kind {
        case .video: return Studio.videoKind
        case .audio: return Studio.audioKind
        case .image: return Studio.imageKind
        case .unsupported: return Studio.unknownKind
        }
    }

    func body(content: Content) -> some View {
        let colors = Self.colors(item)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        VStack(spacing: 0) {
            (selected ? colors.pale : colors.edge).frame(height: 5)
            content
                .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                .padding(2)
        }
        .background(colors.fill)
        .clipShape(shape)
        .overlay(shape.strokeBorder(selected ? colors.pale.opacity(0.7) : .clear))
        .fixedSize(horizontal: hugs, vertical: true)
    }
}

struct JobThumbnail: View {
    let item: JobItem

    var body: some View {
        ZStack {
            Rectangle().fill(Studio.well)
            if let cg = item.thumbnail {
                Image(decorative: cg, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: item.isUnsupported ? "exclamationmark.triangle" : PresetSymbols.kind(item.info?.kind ?? item.kind))
                    .font(.system(size: 18))
                    .foregroundStyle(KindFrame.colors(item).symbol)
            }
        }
        .clipped()
        .animation(.easeOut(duration: 0.2), value: item.thumbnail != nil)
        .accessibilityHidden(true)
    }
}

/// Right-click menu on a file.
struct JobContextMenu: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        if item.status.canConvert && !item.isUnsupported {
            Button(item.status == .done ? "Convert Again" : "Convert") { Task { await model.queue.convert([item.id]) } }
        }
        if item.status == .failed {
            Button("Retry") { Task { await model.queue.retry(item.id, software: false) } }
            if item.failure?.suggestsSoftwareRetry == true {
                Button("Retry with Software Encoder") { Task { await model.queue.retry(item.id, software: true) } }
            }
        }
        if item.status.isActive {
            if item.status == .paused {
                Button("Resume") { Task { await model.queue.resume(item.id) } }
            } else {
                Button("Pause") { Task { await model.queue.pause(item.id) } }
            }
            Button("Skip This File") { Task { await model.queue.cancel(item.id) } }
        }
        if let url = item.result?.outputURL {
            Divider()
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Compare Before and After") { model.compareItem = item }
        }
        Divider()
        Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting(item.sources) }
        if !item.isUnsupported && item.status != .done {
            Button("Edit Settings for This File") {
                model.queue.selection = [item.id]
                model.editSelectedFile()
            }
            Menu("Format for This File") {
                let ids = model.queue.selection.contains(item.id) ? model.queue.selection : [item.id]
                Button("Same as All Files") { model.queue.setPreset(nil, for: ids) }
                Divider()
                ForEach(model.presets.groups, id: \.self) { group in
                    Menu(group.displayName) {
                        ForEach(model.presets.presets(in: group)) { p in
                            Button(p.name) { model.queue.setPreset(p.id, for: ids) }
                        }
                    }
                }
            }
        }
        if item.isUnsupported {
            Button("Why Can't This Be Converted?") { model.unsupportedItem = item }
        }
        if model.queue.selectedItems.filter({ ($0.info?.kind ?? $0.kind) == .video }).count > 1 {
            Divider()
            Button("Merge Selected into One") { model.queue.mergeSelected() }
        }
        if model.queue.selectedItems.contains(where: { ($0.info?.kind ?? $0.kind) == .image }) {
            Button("Stitch Selected into PDF") { model.queue.stitchSelectedIntoPDF() }
        }
        Button("Save Settings as Preset…") {
            if let s = model.queue.effectiveSettings(item), let base = model.queue.effectivePreset(item) {
                var p = base.duplicatedForEditing(named: String(localized: "\(base.name) (mine)"))
                p.settings = s
                model.presets.add(p)
            }
        }
        Divider()
        Button("Remove from Queue", role: .destructive) {
            let ids = model.queue.selection.contains(item.id) ? model.queue.selection : [item.id]
            model.queue.remove(ids, undoManager: NSApp.keyWindow?.undoManager)
        }
        .disabled(item.status.isActive)
    }
}

// MARK: - Words and symbols

/// The four places converted files can go, in plain words.
enum SaveToChoice {
    static func title(_ rule: OutputRule) -> String {
        switch rule {
        case .sameFolder: String(localized: "Next to the Original")
        case .fixedFolder: String(localized: "One Folder")
        case .ask: String(localized: "Ask Each Time")
        case .replaceOriginal: String(localized: "Replace the Original")
        }
    }

    /// The capsule's short label: the folder's name when there is one.
    static func short(_ s: AppSettings) -> String {
        switch s.outputRule {
        case .fixedFolder: s.fixedFolderPath.map { FileManager.default.displayName(atPath: $0) } ?? title(.fixedFolder)
        default: title(s.outputRule)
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

    static func symbol(_ rule: OutputRule) -> String {
        switch rule {
        case .sameFolder: "folder"
        case .fixedFolder: "folder.badge.gearshape"
        case .ask: "questionmark.folder"
        case .replaceOriginal: "arrow.triangle.swap"
        }
    }
}

/// "MOV · HEVC": what a preset makes, in one short chip.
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

/// Sizes and size changes in words.
enum SizeText {
    static func limit(_ mb: Double) -> String {
        mb.rounded() == mb ? String(localized: "Under \(Int(mb)) MB") : String(format: String(localized: "Under %.1f MB"), mb)
    }

    /// "55% smaller", "12% larger", "same size".
    static func change(from inBytes: Int64, to outBytes: Int64) -> String {
        let change = Double(outBytes - inBytes) / Double(max(1, inBytes))
        if abs(change) < 0.01 { return String(localized: "same size") }
        let pct = Int((abs(change) * 100).rounded())
        return change < 0 ? String(localized: "\(pct)% smaller") : String(localized: "\(pct)% larger")
    }
}

/// SF Symbols for presets, groups, media kinds.
enum PresetSymbols {
    static func group(_ g: PresetGroup) -> String {
        switch g {
        case .recommended: "star"
        case .appleDevices: "iphone"
        case .webSocial: "globe"
        case .professional: "film.stack"
        case .audio: "waveform"
        case .images: "photo"
        case .myPresets: "person.crop.circle"
        }
    }

    static func preset(_ p: Preset) -> String {
        switch p.settings.kind {
        case .audio: "waveform"
        case .image, .frame: "photo"
        case .imageSequence: "photo.stack"
        case .animation: "sparkles.rectangle.stack"
        case .pdf: "doc.richtext"
        case .contactSheet: "square.grid.3x3"
        default: p.group == .appleDevices ? "iphone" : (p.group == .webSocial ? "globe" : "film")
        }
    }

    static func kind(_ k: MediaKind) -> String {
        switch k {
        case .video: "film"
        case .audio: "waveform"
        case .image: "photo"
        case .unsupported: "questionmark.square.dashed"
        }
    }
}
