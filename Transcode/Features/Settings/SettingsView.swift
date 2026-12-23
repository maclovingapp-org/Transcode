import ServiceManagement
import SwiftUI
import TranscodeCore

/// Settings, drawn as a deck in its own flat window: sections down the left, each section's settings as cards of
/// rows on the right (what it is and why on the left, the control on the right). Opened with ⌘, ; closed with the
/// × key, Esc or ⌘W.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", performance = "Performance", presets = "Presets", notifications = "Notifications"
        case updates = "Updates", advanced = "Advanced", about = "About"
        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .general: "General"
            case .performance: "Speed"
            case .presets: "Presets"
            case .notifications: "Notifications"
            case .updates: "Updates"
            case .advanced: "Advanced"
            case .about: "About"
            }
        }

        var subtitle: LocalizedStringKey {
            switch self {
            case .general: "Where converted files go, what they're called, and what happens after."
            case .performance: "How many files convert at once, and how Transcode treats power and heat."
            case .presets: "Your own presets: import, export and delete them."
            case .notifications: "A note when a batch finishes, only if you want one."
            case .updates: "How Transcode keeps itself up to date."
            case .advanced: "Logs, folder access and housekeeping."
            case .about: "Version, privacy and credits."
            }
        }

        var icon: String {
            switch self {
            case .general: "folder"
            case .performance: "speed-fast"
            case .presets: "sliders"
            case .notifications: "bell"
            case .updates: "download"
            case .advanced: "settings-cog"
            case .about: "circle-info"
            }
        }
    }

    static let windowID = "settings"
    static let size = CGSize(width: 900, height: 640)

    /// ⌘, and Settings… in the app menu.
    @MainActor static func show(_ model: AppModel, pane: Pane = .general) {
        DeckAuxWindow.show(id: windowID, title: String(localized: "Settings"), size: size, padded: false) {
            SettingsView(initialPane: pane).environment(model)
        }
    }

    @Environment(AppModel.self) private var model
    @State private var pane: Pane

    init(initialPane: Pane = .general) {
        _pane = State(initialValue: initialPane)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Deck.line).frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(pane.title).font(Deck.display(26)).textCase(.uppercase).accessibilityAddTraits(.isHeader)
                    Text(pane.subtitle).font(Deck.monoSmall).foregroundStyle(Deck.inkSecondary)
                }
                .padding(.horizontal, 32)
                .padding(.top, 40)
                .padding(.bottom, 18)
                ScrollView {
                    Group {
                        switch pane {
                        case .general: GeneralSettings()
                        case .performance: PerformanceSettings()
                        case .presets: PresetSettings()
                        case .notifications: NotificationSettings()
                        case .updates: UpdateSettings()
                        case .advanced: AdvancedSettings()
                        case .about: AboutSettings()
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .scrollIndicators(.automatic)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Deck.body)
        .foregroundStyle(Deck.ink)
        .deckControls()
        .onExitCommand { DeckAuxWindow.close(id: Self.windowID) }
        .overlay {
            if let alert = model.deckAlert {
                DeckAlertView(alert: alert) { model.deckAlert = nil }.deckControls()
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("SETTINGS")
                .font(Deck.display(22))
                .padding(.horizontal, 10)
                .padding(.top, 52)
                .padding(.bottom, 14)
            ForEach(Array(Pane.allCases.enumerated()), id: \.element) { i, p in
                let on = pane == p
                Button { pane = p } label: {
                    HStack(spacing: 10) {
                        PixelIcon(p.icon)
                        Text(p.title).font(.system(size: 13, weight: on ? .semibold : .regular, design: .monospaced))
                        Spacer(minLength: 4)
                        Text("⌘\(i + 1)").font(.system(size: 11, design: .monospaced)).opacity(0.6)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 38)
                    .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                    .background(on ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                .accessibilityLabel(p.rawValue)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
            Text("Version \(AppInfo.version)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Deck.inkSecondary)
                .padding(.horizontal, 10)
                .padding(.bottom, 18)
        }
        .padding(.horizontal, 14)
        .frame(width: 236)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Deck.keyRow)
    }
}

// MARK: - Building blocks

/// A titled card of settings rows.
struct SettingsCard<Content: View>: View {
    var title: LocalizedStringKey?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).deckCaption().padding(.leading, 4) }
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .background(Deck.panel.opacity(0.6), in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
        }
        .padding(.bottom, 22)
    }
}

/// One setting: what it is (and, if needed, one line on why) on the left, its control on the right.
struct SettingsRow<Control: View>: View {
    let title: Text
    var detail: String?
    var divider: Bool
    let control: Control

    init(title: LocalizedStringKey, detail: String? = nil, divider: Bool = true, @ViewBuilder control: () -> Control) {
        self.title = Text(title)
        self.detail = detail
        self.divider = divider
        self.control = control()
    }

    @_disfavoredOverload
    init(title: String, detail: String? = nil, divider: Bool = true, @ViewBuilder control: () -> Control) {
        self.title = Text(title)
        self.detail = detail
        self.divider = divider
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                title.font(.system(size: 13, weight: .medium, design: .monospaced))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Deck.inkSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control
                .frame(minWidth: 140, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .overlay(alignment: .bottom) {
            if divider { Rectangle().fill(Deck.hairline).frame(height: 1).padding(.horizontal, 16) }
        }
    }
}

/// A switch on its own, for settings rows.
private struct RowToggle: View {
    @Binding var isOn: Bool
    let label: LocalizedStringKey

    var body: some View {
        Toggle(label, isOn: $isOn).labelsHidden()
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard(title: "Saving") {
                SettingsRow(title: "Save converted files", detail: SaveToChoice.detail(s.outputRule)) {
                    DeckPicker("Save converted files", selection: $s.outputRule) {
                        Text("Next to the original").tag(OutputRule.sameFolder)
                        Text("In one folder").tag(OutputRule.fixedFolder)
                        Text("Ask each time").tag(OutputRule.ask)
                        Text("Replace the original").tag(OutputRule.replaceOriginal)
                    }
                    .labelsHidden()
                }
                if s.outputRule == .fixedFolder {
                    SettingsRow(title: "Folder", detail: s.fixedFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? String(localized: "None chosen yet")) {
                        Button("Choose…") {
                            Task {
                                if let url = await model.folders.chooseFolder(message: String(localized: "Choose where converted files go.")) {
                                    s.fixedFolderBookmark = FolderAccess.fileBookmark(url)
                                    s.fixedFolderPath = url.path
                                }
                            }
                        }
                    }
                }
                SettingsRow(title: "File name",
                            detail: String(localized: "Tokens: {name} {preset} {width}x{height} {date} {codec}\nExample: \(NamingTemplate.render(s.namingTemplate, .init(name: "Holiday", preset: "Smart HEVC", width: 1920, height: 1080, codec: "HEVC"))).mp4"),
                            divider: false) {
                    TextField("File name", text: $s.namingTemplate, prompt: Text(NamingTemplate.defaultTemplate))
                        .labelsHidden()
                        .frame(width: 230)
                }
            }
            SettingsCard(title: "Format") {
                SettingsRow(title: "Starting format", detail: String(localized: "What new files use until you pick another with FORMAT."), divider: false) {
                    PresetPicker(target: .defaultPreset).labelsHidden()
                }
            }
            SettingsCard(title: "When a batch finishes") {
                SettingsRow(title: "Then") {
                    DeckPicker("Then", selection: $s.afterConversion) {
                        Text("Do nothing").tag(AppSettings.AfterConversion.nothing)
                        Text("Show in Finder").tag(AppSettings.AfterConversion.revealInFinder)
                        Text("Quit Transcode").tag(AppSettings.AfterConversion.quit)
                    }
                    .labelsHidden()
                }
                SettingsRow(title: "Play a sound") { RowToggle(isOn: $s.playSound, label: "Play a sound") }
                SettingsRow(title: "Keep my Mac awake while converting",
                            detail: String(localized: "Your Mac goes back to its normal sleep schedule when the queue is done."),
                            divider: false) {
                    RowToggle(isOn: $s.keepAwakeWhileConverting, label: "Keep my Mac awake while converting")
                }
            }
            SettingsCard(title: "Menu bar") {
                SettingsRow(title: "Quick-drop icon in the menu bar",
                            detail: String(localized: "Drop files on it to convert them with your current format. Also opens Transcode at login."),
                            divider: s.menuBarQuickDrop && LoginItem.requiresApproval) {
                    RowToggle(isOn: Binding(get: { s.menuBarQuickDrop }, set: { on in
                        s.menuBarQuickDrop = on
                        LoginItem.set(on)
                    }), label: "Quick-drop icon in the menu bar")
                }
                if s.menuBarQuickDrop && LoginItem.requiresApproval {
                    SettingsRow(title: "macOS needs your OK", detail: String(localized: "Allow Transcode in Login Items & Extensions."), divider: false) {
                        Button("Open Login Items") { LoginItem.openSettings() }
                    }
                }
            }
        }
    }
}

// MARK: - Speed

private struct PerformanceSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard(title: "Converting") {
                SettingsRow(title: "Files at the same time",
                            detail: String(localized: "Automatic matches the video encoders on \(model.capabilities?.chipName ?? "this Mac"). Images always run several at once.")) {
                    DeckPicker("Files at the same time", selection: $s.concurrency) {
                        ForEach(AppSettings.Concurrency.allCases) { c in
                            Text(c == .auto ? "Automatic (\(model.capabilities?.recommendedVideoConcurrency ?? 1))" : c.label).tag(c)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: s.concurrency) { model.queue.applyConcurrency() }
                }
                SettingsRow(title: "Allow software encoding",
                            detail: String(localized: "Falls back to Apple's slower software encoders when the hardware refuses a setting. Never silently."),
                            divider: false) {
                    RowToggle(isOn: $s.allowSoftwareEncoding, label: "Allow software encoding")
                        .onChange(of: s.allowSoftwareEncoding) { model.queue.refreshAllSummaries() }
                }
            }
            SettingsCard(title: "Power and heat") {
                SettingsRow(title: "Save power in Low Power Mode") {
                    RowToggle(isOn: $s.efficientOnBattery, label: "Save power in Low Power Mode")
                }
                SettingsRow(title: "Run cooler when my Mac is hot",
                            detail: String(localized: "When macOS reports serious heat, Transcode converts one file at a time and says so.")) {
                    RowToggle(isOn: $s.coolDownWhenHot, label: "Run cooler when my Mac is hot")
                }
                SettingsRow(title: "Right now", divider: false) {
                    Text(stateText).font(Deck.display(24))
                }
            }
        }
        .onChange(of: s.efficientOnBattery) { model.queue.apply(conditions: model.conditions) }
        .onChange(of: s.coolDownWhenHot) { model.queue.apply(conditions: model.conditions) }
    }

    private var stateText: String {
        let t: String = switch model.conditions.thermal {
        case .nominal: String(localized: "COOL")
        case .fair: String(localized: "WARM")
        case .serious: String(localized: "HOT")
        case .critical: String(localized: "VERY HOT")
        @unknown default: String(localized: "UNKNOWN")
        }
        return model.conditions.lowPowerMode ? String(localized: "\(t) · LOW POWER") : t
    }
}

// MARK: - Presets

private struct PresetSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard(title: "My presets") {
                if model.presets.user.isEmpty {
                    SettingsRow(title: "No presets of your own yet",
                                detail: String(localized: "Edit a file with EDIT, then choose Save Settings as Preset from its right-click menu."),
                                divider: false) { EmptyView() }
                }
                ForEach(Array(model.presets.user.enumerated()), id: \.element.id) { i, p in
                    SettingsRow(title: p.name, detail: p.summary.isEmpty ? nil : p.summary,
                                divider: i < model.presets.user.count - 1) {
                        HStack(spacing: 12) {
                            PixelIcon(PixelIcons.preset(p))
                            Button(role: .destructive) { model.presets.remove(p.id) } label: { PixelIcon("trash", size: 24) }
                                .buttonStyle(.deckGhost)
                                .deckHelp("Delete preset")
                                .accessibilityLabel("Delete \(p.name)")
                        }
                    }
                }
            }
            SettingsCard(title: "Share") {
                SettingsRow(title: "Import presets", detail: String(localized: "Adds presets from a .transcodepreset file.")) {
                    Button("Import…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.transcodePreset, .json]
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK { panel.urls.forEach { _ = try? model.presets.importFile($0) } }
                    }
                }
                SettingsRow(title: "Export my presets", detail: String(localized: "Saves your own presets to one file you can share."), divider: false) {
                    Button("Export…") {
                        let panel = NSSavePanel()
                        panel.allowedContentTypes = [.transcodePreset]
                        panel.nameFieldStringValue = "My Presets.transcodepreset"
                        if panel.runModal() == .OK, let url = panel.url, let data = try? model.presets.exportData(model.presets.user) {
                            try? data.write(to: url)
                        }
                    }
                    .disabled(model.presets.user.isEmpty)
                }
            }
            Text("\(model.presets.available.count) presets work on this Mac; \(model.presets.all.count - model.presets.available.count) are hidden because it can't run them.")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Deck.inkSecondary)
                .padding(.leading, 4)
        }
    }
}

// MARK: - Notifications

private struct NotificationSettings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard(title: "When a batch finishes") {
                NotificationToggle()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
            }
            Text("Transcode never asks for notification permission on its own.")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Deck.inkSecondary)
                .padding(.leading, 4)
        }
    }
}

// MARK: - Updates

private struct UpdateSettings: View {
    @Environment(AppModel.self) private var model
    @State private var auto = true
    @State private var download = false
    @State private var interval: TimeInterval = 86_400

    var body: some View {
        @Bindable var updater = model.updater
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard(title: "Automatic updates") {
                SettingsRow(title: "Check for updates automatically") {
                    RowToggle(isOn: $auto, label: "Check for updates automatically")
                        .onChange(of: auto) { _, v in model.updater.automaticallyChecks = v }
                }
                SettingsRow(title: "Download updates automatically",
                            detail: String(localized: "An update never interrupts a conversion; it installs when the queue is idle.")) {
                    RowToggle(isOn: $download, label: "Download updates automatically")
                        .onChange(of: download) { _, v in model.updater.automaticallyDownloads = v }
                        .disabled(!auto)
                }
                SettingsRow(title: "How often") {
                    DeckPicker("How often", selection: $interval) {
                        Text("Daily").tag(86_400.0)
                        Text("Weekly").tag(604_800.0)
                    }
                    .labelsHidden()
                    .onChange(of: interval) { _, v in model.updater.checkInterval = v }
                    .disabled(!auto)
                }
                SettingsRow(title: "Get beta updates", detail: String(localized: "Try new versions before everyone else."), divider: false) {
                    RowToggle(isOn: $updater.betaUpdates, label: "Get beta updates")
                }
            }
            SettingsCard(title: "Check now") {
                SettingsRow(title: lastCheckTitle,
                            detail: String(localized: "Updates are verified with an EdDSA signature before they install."),
                            divider: false) {
                    Button("Check Now") { model.updater.checkForUpdates() }
                        .disabled(!model.updater.canCheckForUpdates)
                }
            }
        }
        .onAppear {
            auto = model.updater.automaticallyChecks
            download = model.updater.automaticallyDownloads
            interval = model.updater.checkInterval
        }
    }

    private var lastCheckTitle: LocalizedStringKey {
        guard let d = model.updater.lastCheck else { return "Not checked yet" }
        return "Last checked \(d.formatted(.relative(presentation: .named)))"
    }
}

// MARK: - Advanced

private struct AdvancedSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        @Bindable var s = model.settings
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard(title: "Logs") {
                SettingsRow(title: "Log detail", detail: String(localized: "Verbose logs help when you report a problem.")) {
                    DeckPicker("Log detail", selection: $s.logLevel) {
                        Text("Normal").tag(AppSettings.LogLevel.normal)
                        Text("Verbose").tag(AppSettings.LogLevel.verbose)
                    }
                    .labelsHidden()
                }
                SettingsRow(title: "Log files", divider: false) {
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: TranscodeLog.logsDirectory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(TranscodeLog.logsDirectory)
                    }
                }
            }
            SettingsCard(title: "Folder access") {
                let folders = model.folders.rememberedFolders
                SettingsRow(title: folders.isEmpty ? String(localized: "No folders yet") : String(localized: "\(folders.count) folders"),
                            detail: folders.isEmpty
                                ? String(localized: "Transcode hasn't been given access to any folders.")
                                : folders.map { ($0.path as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n"),
                            divider: false) {
                    if !folders.isEmpty {
                        Button("Revoke All") { model.folders.forgetAll() }
                    }
                }
            }
            SettingsCard(title: "Housekeeping") {
                SettingsRow(title: "This Mac's capabilities", detail: String(localized: "Look again at which encoders this Mac has.")) {
                    Button("Re-check") { model.loadCapabilities(forceRefresh: true) }
                }
                SettingsRow(title: "Thumbnails") {
                    Button("Clear Cache") { Task { await ThumbnailService.shared.clear() } }
                }
                SettingsRow(title: "Welcome guide") {
                    Button("Show Again") { TranscodeOnboarding.show(model) }
                }
                SettingsRow(title: "Reset all settings", detail: String(localized: "Your presets and converted files are kept."), divider: false) {
                    Button("Reset…", role: .destructive) { confirmReset = true }
                }
            }
        }
        .onChange(of: confirmReset) { _, ask in
            guard ask else { return }
            confirmReset = false
            model.deckAlert = DeckAlert(
                title: String(localized: "RESET ALL SETTINGS?"),
                message: String(localized: "Your presets and converted files are kept. Settings take effect after relaunch."),
                confirm: String(localized: "RESET"), cancel: String(localized: "CANCEL"), destructive: true
            ) {
                model.settings.resetAll()
                model.folders.forgetAll()
            }
        }
    }
}

// MARK: - About

private struct AboutSettings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard {
                HStack(spacing: 18) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("TRANSCODE").font(Deck.display(26))
                        Text("Version \(AppInfo.version)")
                            .font(Deck.monoSmall)
                            .foregroundStyle(Deck.inkSecondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("about-version")
                    }
                    Spacer()
                }
                .padding(16)
            }
            SettingsCard(title: "Privacy") {
                SettingsRow(title: "Nothing leaves your Mac",
                            detail: String(localized: "No analytics, no telemetry, no crash uploads. The only network traffic is the update check."),
                            divider: false) { PixelIcon("check") }
            }
            SettingsCard(title: "Made with") {
                SettingsRow(title: "Apple's media frameworks",
                            detail: String(localized: "AVFoundation, VideoToolbox, Core Image, Metal and ImageIO."),
                            divider: true) { PixelIcon("cpu") }
                SettingsRow(title: "Credits", detail: String(localized: "Sparkle, the Handjet font and Pixelarticons."), divider: false) {
                    Button("Acknowledgements") { AcknowledgementsWindow.show() }
                }
            }
        }
    }
}

enum AppInfo {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—" }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—" }
}
