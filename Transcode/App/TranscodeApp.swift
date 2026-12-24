import AppKit
import MaclovingAbout
import MaclovingOnboarding
import ServiceManagement
import SwiftUI
import TranscodeCore

@main
struct TranscodeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Transcode", id: "main") {
            MainWindow()
                .environment(model)
                .onOpenURL { model.handle(url: $0) }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(AppModel.isUnitTesting ? .suppressed : .presented)
        .windowStyle(.hiddenTitleBar)
        .commands {
            MaclovingAboutCommand()
            TranscodeCommands(model: model)
        }

        Window("What can Transcode convert?", id: "capabilities") {
            CapabilitiesView()
                .environment(model)
                .containerBackground(Studio.pane, for: .window)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)

        MenuBarExtra("Transcode", image: "MenuBarIcon", isInserted: menuBarBinding) {
            QuickDropView()
                .environment(model)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarBinding: Binding<Bool> {
        Binding(get: { model.settings.menuBarQuickDrop && !AppModel.isUnitTesting }, set: { model.settings.menuBarQuickDrop = $0 })
    }
}

/// Menu commands. They deliberately don't read the selection in `body` (e.g. for `.disabled`):
/// that would re-evaluate the app's scene graph on every click. Each action checks for itself.
struct TranscodeCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Settings opens in its own window with a category sidebar and search.
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { SettingsView.show(model) }
                .keyboardShortcut(",")
        }
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { model.updater.checkForUpdates() }
                .disabled(!model.updater.canCheckForUpdates)
        }
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.openPanel() }
                .keyboardShortcut("o")
            Button("Add Folder…") { model.openPanel(folders: true) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Menu("Open Recent") {
                ForEach(NSDocumentController.shared.recentDocumentURLs, id: \.self) { url in
                    Button(url.lastPathComponent) { model.open([url]) }
                }
                Divider()
                Button("Clear Menu") { NSDocumentController.shared.clearRecentDocuments(nil) }
            }
            Divider()
            Button("Convert Selected") {
                let ids = Array(model.queue.selection)
                Task { await model.queue.convert(ids) }
            }
            .keyboardShortcut(.return, modifiers: [.command])
            Button("Convert All") { Task { await model.queue.convertAll() } }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            Divider()
            Button("Export Presets…") { exportPresets() }
            Button("Import Presets…") { importPresets() }
        }
        CommandMenu("Job") {
            Button("Pause All") { Task { await model.queue.pauseAll() } }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("Resume All") { Task { await model.queue.resumeAll() } }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Button("Cancel Selected") {
                for id in model.queue.selection { Task { await model.queue.cancel(id) } }
            }
            .keyboardShortcut(".")
            Button("Retry Selected") {
                for id in model.queue.selection { Task { await model.queue.retry(id, software: false) } }
            }
            Divider()
            Button("Merge Selected into One") { model.queue.mergeSelected() }
            Button("Stitch Selected Images into PDF") { model.queue.stitchSelectedIntoPDF() }
            Divider()
            Button("Reveal in Finder") {
                let urls = model.queue.selectedItems.compactMap { $0.result?.outputURL ?? $0.primaryURL }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Compare Before and After") { model.compareItem = model.queue.selectedItems.first { $0.result != nil } }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            Divider()
            Button("Remove from Queue") {
                model.queue.remove(model.queue.selection, undoManager: NSApp.keyWindow?.undoManager)
            }
            .keyboardShortcut(.delete, modifiers: [.command])
            Button("Clear Finished") { model.queue.clearFinished() }
        }
        // The sidebar is always visible.
        CommandGroup(replacing: .sidebar) {}
        CommandGroup(after: .sidebar) {
            Button("Queue") { model.sidebarSelection = .queue }
                .keyboardShortcut("1", modifiers: [.command])
            Button("Finished") { model.sidebarSelection = .completed }
                .keyboardShortcut("2", modifiers: [.command])
            Button("Presets") { model.sidebarSelection = .presets }
                .keyboardShortcut("3", modifiers: [.command])
            Divider()
            Toggle("Show Side Panel", isOn: Binding(get: { model.settings.inspectorVisible }, set: { model.settings.inspectorVisible = $0 }))
                .keyboardShortcut("i", modifiers: [.command])
            Button("Edit Selected File") { model.editSelectedFile() }
                .keyboardShortcut("e", modifiers: [.command])
            Button("Choose Format…") {
                model.sidebarSelection = .queue
                model.showFormatSheet = true
            }
            .keyboardShortcut("p", modifiers: [.command])
            Toggle("Show Preview", isOn: Binding(get: { model.showPreview }, set: { model.showPreview = $0 }))
                .keyboardShortcut("y", modifiers: [.command])
            Picker("Layout", selection: Binding(get: { model.settings.gridLayout }, set: { model.settings.gridLayout = $0 })) {
                Text("As Grid").tag(true)
                Text("As List").tag(false)
            }
            Divider()
        }
        CommandGroup(replacing: .help) {
            Button("What can Transcode convert?") { openWindow(id: "capabilities") }
            Button(MaclovingOnboarding.welcomeTitle) { TranscodeOnboarding.show(model) }
            Divider()
            Button("Reveal Logs") {
                try? FileManager.default.createDirectory(at: TranscodeLog.logsDirectory, withIntermediateDirectories: true)
                NSWorkspace.shared.open(TranscodeLog.logsDirectory)
            }
            Button("Acknowledgements") { AcknowledgementsWindow.show() }
            Button("Report a Problem…") { NSWorkspace.shared.open(URL(string: "https://macloving.app/support")!) }
        }
    }

    private func exportPresets() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.transcodePreset]
        panel.nameFieldStringValue = "My Presets.transcodepreset"
        let presets = model.presets.user.isEmpty ? model.presets.all : model.presets.user
        guard panel.runModal() == .OK, let url = panel.url, let data = try? model.presets.exportData(presets) else { return }
        try? data.write(to: url)
    }

    private func importPresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.transcodePreset, .json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { _ = try? model.presets.importFile(url) }
    }
}

/// Registers/unregisters the optional login item for the menu-bar quick drop.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            TranscodeLog.scheduler.error("Login item change failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
