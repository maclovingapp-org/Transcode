import AppKit
import MaclovingAbout
import SwiftUI
import TranscodeCore
import UniformTypeIdentifiers

/// Settings: a window of its own with real window buttons, categories on the left (with search),
/// and grouped native controls on the right.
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

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .performance: "gauge.with.dots.needle.67percent"
            case .presets: "slider.horizontal.3"
            case .notifications: "bell.badge"
            case .updates: "arrow.down.circle"
            case .advanced: "wrench.and.screwdriver"
            case .about: "info.circle"
            }
        }

        /// Words a search can match, beyond the title.
        var keywords: String {
            switch self {
            case .general: "save folder file name format default after batch finish sound awake sleep menu bar quick drop login"
            case .performance: "speed files at the same time concurrency software encoding power battery low power heat hot cool thermal"
            case .presets: "presets import export delete share my"
            case .notifications: "notifications alert banner done"
            case .updates: "updates automatic download beta check sparkle"
            case .advanced: "logs folder access revoke capabilities thumbnails cache welcome guide onboarding reset"
            case .about: "about version privacy credits acknowledgements licence license"
            }
        }
    }

    static let windowID = "settings"
    static let size = CGSize(width: 780, height: 560)

    /// ⌘, and Settings… in the app menu.
    @MainActor static func show(_ model: AppModel, pane: Pane = .general) {
        if let window = AuxWindow.window(id: windowID) {
            NotificationCenter.default.post(name: .showSettingsPane, object: pane.rawValue)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        AuxWindow.show(id: windowID, title: String(localized: "Transcode Settings"), size: size, minSize: CGSize(width: 680, height: 440)) {
            SettingsView(initialPane: pane).environment(model)
        }
    }

    @Environment(AppModel.self) private var model
    @State private var pane: Pane
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    init(initialPane: Pane = .general) {
        _pane = State(initialValue: initialPane)
    }

    private var shownPanes: [Pane] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Pane.allCases }
        return Pane.allCases.filter { $0.rawValue.localizedCaseInsensitiveContains(q) || $0.keywords.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 200)
            VStack(alignment: .leading, spacing: 0) {
                Text(pane.title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 28)
                    .padding(.top, 18)
                    .padding(.bottom, 4)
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
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .background(Studio.canvas)
            .padding(.leading, Metrics.paneGap)
            .background(Studio.gap)
        }
        .ignoresSafeArea()
        .studioSurface()
        .appAlert(Binding(get: { model.alert }, set: { model.alert = $0 }))
        .onReceive(NotificationCenter.default.publisher(for: .showSettingsPane)) { note in
            if let raw = note.object as? String, let p = Pane(rawValue: raw) { pane = p }
        }
        .onChange(of: search) {
            if let first = shownPanes.first, !shownPanes.contains(pane) { pane = first }
        }
        .background { FindShortcut { searchFocused = true } }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onExitCommand { search = "" }
                    .accessibilityLabel("Search settings")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Studio.well, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).inset(by: 0.5).stroke(searchFocused ? Studio.tint : Studio.hairline))

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(shownPanes) { p in
                        SidebarRow(title: p.title, symbol: p.symbol, isSelected: p == pane) { pane = p }
                    }
                    if shownPanes.isEmpty {
                        Text("No settings match “\(search)”.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.top, 6)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 12)
        .padding(.top, Metrics.trafficLightsInset)
        .padding(.bottom, 12)
    }
}

extension Notification.Name {
    static let showSettingsPane = Notification.Name("TranscodeShowSettingsPane")
}

// MARK: - General

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Section("Saving") {
                Picker("Save converted files", selection: $s.outputRule) {
                    Text("Next to the original").tag(OutputRule.sameFolder)
                    Text("In one folder").tag(OutputRule.fixedFolder)
                    Text("Ask each time").tag(OutputRule.ask)
                    Text("Replace the original").tag(OutputRule.replaceOriginal)
                }
                .onChange(of: s.outputRule) { model.queue.refreshAllSummaries() }
                if s.outputRule == .fixedFolder {
                    LabeledContent("Folder") {
                        HStack {
                            Text(s.fixedFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? String(localized: "None chosen yet"))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Button("Choose…") {
                                Task {
                                    if let url = await model.folders.chooseFolder(message: String(localized: "Choose where converted files go.")) {
                                        s.fixedFolderBookmark = FolderAccess.fileBookmark(url)
                                        s.fixedFolderPath = url.path
                                        model.queue.refreshAllSummaries()
                                    }
                                }
                            }
                        }
                    }
                }
                TextField("File name", text: $s.namingTemplate, prompt: Text(NamingTemplate.defaultTemplate))
                    .onChange(of: s.namingTemplate) { model.queue.refreshAllSummaries() }
                Text("You can use {name} {preset} {width}x{height} {date} {codec}. Example: \(NamingTemplate.render(s.namingTemplate, .init(name: "Holiday", preset: "Smart HEVC", width: 1920, height: 1080, codec: "HEVC"))).mp4")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Section {
                PresetPicker(target: .defaultPreset, title: "Starting format")
            } header: {
                Text("Format")
            } footer: {
                Text("What new files use until you choose another format.")
            }
            Section("When a Batch Finishes") {
                Picker("Then", selection: $s.afterConversion) {
                    Text("Do nothing").tag(AppSettings.AfterConversion.nothing)
                    Text("Show in Finder").tag(AppSettings.AfterConversion.revealInFinder)
                    Text("Quit Transcode").tag(AppSettings.AfterConversion.quit)
                }
                Toggle("Play a sound", isOn: $s.playSound)
                Toggle(isOn: $s.keepAwakeWhileConverting) {
                    Text("Keep my Mac awake while converting")
                    Text("Your Mac goes back to its normal sleep schedule when the queue is done.")
                }
            }
            Section("Menu Bar") {
                Toggle(isOn: Binding(get: { s.menuBarQuickDrop }, set: { on in
                    s.menuBarQuickDrop = on
                    LoginItem.set(on)
                })) {
                    Text("Quick-drop icon in the menu bar")
                    Text("Drop files on it to convert them with your current format. Also opens Transcode when you log in.")
                }
                if s.menuBarQuickDrop && LoginItem.requiresApproval {
                    LabeledContent {
                        Button("Open Login Items") { LoginItem.openSettings() }
                    } label: {
                        Text("macOS needs your OK")
                        Text("Allow Transcode in Login Items & Extensions.")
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
        Form {
            Section("Converting") {
                Picker(selection: $s.concurrency) {
                    ForEach(AppSettings.Concurrency.allCases) { c in
                        Text(c == .auto ? "Automatic (\(model.capabilities?.recommendedVideoConcurrency ?? 1))" : c.label).tag(c)
                    }
                } label: {
                    Text("Files at the same time")
                    Text("Automatic matches the video encoders on \(model.capabilities?.chipName ?? "this Mac"). Images always run several at once.")
                }
                .onChange(of: s.concurrency) { model.queue.applyConcurrency() }
                Toggle(isOn: $s.allowSoftwareEncoding) {
                    Text("Allow software encoding")
                    Text("Uses Apple's slower software encoders when the hardware refuses a setting. Transcode always tells you when it does.")
                }
                .onChange(of: s.allowSoftwareEncoding) { model.queue.refreshAllSummaries() }
            }
            Section("Power and Heat") {
                Toggle("Save power in Low Power Mode", isOn: $s.efficientOnBattery)
                Toggle(isOn: $s.coolDownWhenHot) {
                    Text("Run cooler when my Mac is hot")
                    Text("When macOS reports serious heat, Transcode converts one file at a time and says so.")
                }
                LabeledContent("Right now", value: stateText)
            }
        }
        .onChange(of: s.efficientOnBattery) { model.queue.apply(conditions: model.conditions) }
        .onChange(of: s.coolDownWhenHot) { model.queue.apply(conditions: model.conditions) }
    }

    private var stateText: String {
        let t: String = switch model.conditions.thermal {
        case .nominal: String(localized: "Cool")
        case .fair: String(localized: "Warm")
        case .serious: String(localized: "Hot")
        case .critical: String(localized: "Very hot")
        @unknown default: String(localized: "Unknown")
        }
        return model.conditions.lowPowerMode ? String(localized: "\(t), Low Power Mode on") : t
    }
}

// MARK: - Presets

private struct PresetSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                if model.presets.user.isEmpty {
                    Text("No presets of your own yet. Change a file's settings, then choose Save Settings as Preset from its right-click menu.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.presets.user) { p in
                    LabeledContent {
                        Button(role: .destructive) {
                            model.alert = AppAlert(
                                title: String(localized: "Delete “\(p.name)”?"),
                                message: String(localized: "It's removed from your presets. Files you already converted aren't affected."),
                                confirm: String(localized: "Delete"), cancel: String(localized: "Cancel"), destructive: true
                            ) { model.presets.remove(p.id) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Delete preset")
                        .accessibilityLabel("Delete \(p.name)")
                    } label: {
                        Label { Text(p.name); if !p.summary.isEmpty { Text(p.summary) } } icon: { Image(systemName: PresetSymbols.preset(p)) }
                    }
                }
            } header: {
                Text("My Presets")
            }
            Section {
                LabeledContent {
                    Button("Import…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.transcodePreset, .json]
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK { panel.urls.forEach { _ = try? model.presets.importFile($0) } }
                    }
                } label: {
                    Text("Import presets")
                    Text("Adds presets from a .transcodepreset file.")
                }
                LabeledContent {
                    Button("Export…") {
                        let panel = NSSavePanel()
                        panel.allowedContentTypes = [.transcodePreset]
                        panel.nameFieldStringValue = "My Presets.transcodepreset"
                        if panel.runModal() == .OK, let url = panel.url, let data = try? model.presets.exportData(model.presets.user) {
                            try? data.write(to: url)
                        }
                    }
                    .disabled(model.presets.user.isEmpty)
                } label: {
                    Text("Export my presets")
                    Text("Saves your own presets to one file you can share.")
                }
            } header: {
                Text("Share")
            } footer: {
                Text("\(model.presets.available.count) presets work on this Mac; \(model.presets.all.count - model.presets.available.count) are hidden because it can't run them.")
            }
        }
    }
}

// MARK: - Notifications

private struct NotificationSettings: View {
    var body: some View {
        Form {
            Section {
                NotificationToggle()
            } header: {
                Text("When a Batch Finishes")
            } footer: {
                Text("Transcode only asks for permission when you turn this on.")
            }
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
        Form {
            Section("Automatic Updates") {
                Toggle("Check for updates automatically", isOn: $auto)
                    .onChange(of: auto) { _, v in model.updater.automaticallyChecks = v }
                Toggle(isOn: $download) {
                    Text("Download updates automatically")
                    Text("An update never interrupts a conversion. It installs when the queue is idle.")
                }
                .onChange(of: download) { _, v in model.updater.automaticallyDownloads = v }
                .disabled(!auto)
                Picker("How often", selection: $interval) {
                    Text("Daily").tag(86_400.0)
                    Text("Weekly").tag(604_800.0)
                }
                .onChange(of: interval) { _, v in model.updater.checkInterval = v }
                .disabled(!auto)
                Toggle(isOn: $updater.betaUpdates) {
                    Text("Get beta updates")
                    Text("Try new versions before everyone else.")
                }
            }
            Section {
                LabeledContent {
                    Button("Check Now") { model.updater.checkForUpdates() }
                        .disabled(!model.updater.canCheckForUpdates)
                } label: {
                    Text(lastCheckTitle)
                    Text("Updates are checked with a digital signature before they install.")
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

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Section("Logs") {
                Picker(selection: $s.logLevel) {
                    Text("Normal").tag(AppSettings.LogLevel.normal)
                    Text("Verbose").tag(AppSettings.LogLevel.verbose)
                } label: {
                    Text("Log detail")
                    Text("Verbose logs help when you report a problem.")
                }
                LabeledContent("Log files") {
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: TranscodeLog.logsDirectory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(TranscodeLog.logsDirectory)
                    }
                }
            }
            Section("Folder Access") {
                let folders = model.folders.rememberedFolders
                LabeledContent {
                    if !folders.isEmpty {
                        Button("Revoke All") { model.folders.forgetAll() }
                    }
                } label: {
                    Text(folders.isEmpty ? String(localized: "No folders yet") : String(localized: "\(folders.count) folders"))
                    Text(folders.isEmpty
                         ? String(localized: "Transcode hasn't been given access to any folders.")
                         : folders.map { ($0.path as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n"))
                }
            }
            Section("Housekeeping") {
                LabeledContent {
                    Button("Check Again") { model.loadCapabilities(forceRefresh: true) }
                } label: {
                    Text("This Mac's capabilities")
                    Text("Look again at which encoders this Mac has.")
                }
                LabeledContent("Thumbnails") {
                    Button("Clear Cache") { Task { await ThumbnailService.shared.clear() } }
                }
                LabeledContent("Welcome guide") {
                    Button("Show Again") { TranscodeOnboarding.show(model) }
                }
                LabeledContent {
                    Button("Reset…", role: .destructive) {
                        model.alert = AppAlert(
                            title: String(localized: "Reset all settings?"),
                            message: String(localized: "Your presets and converted files are kept. Some settings take effect after you reopen Transcode."),
                            confirm: String(localized: "Reset"), cancel: String(localized: "Cancel"), destructive: true
                        ) {
                            model.settings.resetAll()
                            model.folders.forgetAll()
                        }
                    }
                } label: {
                    Text("Reset all settings")
                    Text("Your presets and converted files are kept.")
                }
            }
        }
    }
}

// MARK: - About

private struct AboutSettings: View {
    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Transcode").font(.title3.weight(.semibold))
                        Text("Version \(AppInfo.version)")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("about-version")
                        Text(MaclovingAbout.copyright).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            Section("Privacy") {
                Label {
                    Text("Nothing leaves your Mac")
                    Text("No analytics, no telemetry, no crash uploads. The only network traffic is the update check.")
                } icon: {
                    Image(systemName: "lock.shield").foregroundStyle(.green)
                }
            }
            Section("Made With") {
                Label {
                    Text("Apple's media frameworks")
                    Text("AVFoundation, VideoToolbox, Core Image, Metal and ImageIO.")
                } icon: {
                    Image(systemName: "cpu")
                }
                LabeledContent {
                    Button("Acknowledgements") { AcknowledgementsWindow.show() }
                } label: {
                    Text("Credits")
                    Text("Sparkle and other open-source software.")
                }
            }
        }
    }
}

enum AppInfo {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—" }
    /// For Sparkle and tests only. Never shown anywhere.
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—" }
}
