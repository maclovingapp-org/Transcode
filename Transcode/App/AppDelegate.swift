import AppKit
import MaclovingOnboarding
import TranscodeCore

/// Minimal delegate: Dock / Open With / Quick Action drops, the Services menu and quit protection.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel? { AppModel.shared }
    private var pendingURLs: [URL] = []
    private var termSource: DispatchSourceSignal?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Transcode is light only (owner decision, 2026-11-14), whatever the Mac's appearance.
        NSApp.appearance = NSAppearance(named: .aqua)
        #if DEBUG
        // Offscreen design renders: no Dock icon, no menu bar, never the active app.
        if DesignRender.isEnabled { NSApp.setActivationPolicy(.prohibited) }
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Design review: `-removeFromQueue PATH` takes a file back out of the saved queue.
        if let i = CommandLine.arguments.firstIndex(of: "-removeFromQueue"), let path = CommandLine.arguments.dropFirst(i + 1).first, let model {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                model.queue.remove(Set(model.queue.items.filter { $0.primaryURL.path == path }.map(\.id)))
                model.queue.persist()
            }
        }
        // Design review: `-inspector on|off` shows or hides the SET panel.
        if let i = CommandLine.arguments.firstIndex(of: "-inspector"), let model {
            model.settings.inspectorVisible = CommandLine.arguments.dropFirst(i + 1).first == "on"
        }
        // Design review: `-showSettings PANE` shows the Settings view (on that pane) in a window of its own.
        if let i = CommandLine.arguments.firstIndex(of: "-showSettings"), let model {
            let pane = CommandLine.arguments.dropFirst(i + 1).first.flatMap(SettingsView.Pane.init(rawValue:)) ?? .general
            DispatchQueue.main.async { SettingsView.show(model, pane: pane) }
        }
        // Design review: `-showWelcome N` opens the welcome on page N (0-based).
        if let i = CommandLine.arguments.firstIndex(of: "-showWelcome"), let model {
            let page = CommandLine.arguments.dropFirst(i + 1).first.flatMap(Int.init) ?? 0
            DispatchQueue.main.async { TranscodeOnboarding.show(model, startPage: page) }
        }
        // Design review: `-onboardingSnapshots` writes every onboarding page, light and dark, to tmp/Onboarding and quits.
        if CommandLine.arguments.contains("-onboardingSnapshots"), let model {
            DispatchQueue.main.async {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Onboarding", isDirectory: true)
                try? FileManager.default.removeItem(at: dir)
                TranscodeOnboarding.writeSnapshots(to: dir, model: model)
                NSApp.terminate(nil)
            }
        }
        #endif
        // `kill <pid>` (Scripts/install.sh) quits like ⌘Q: queue saved, running conversions confirmed first.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termSource = source
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        if !pendingURLs.isEmpty, let model {
            model.open(pendingURLs)
            pendingURLs = []
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let (schemes, files) = (urls.filter { $0.scheme == "transcode" }, urls.filter(\.isFileURL))
        guard let model else { pendingURLs += files; return }
        schemes.forEach(model.handle(url:))
        if !files.isEmpty { model.open(files) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.queue.hasWork else { return .terminateNow }
// Asked on the deck itself, then answered asynchronously.
        guard let window = NSApp.windows.first(where: { $0.title == "Transcode" && $0.isVisible && !($0 is NSPanel) }) else {
            return .terminateNow
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        model.deckAlert = DeckAlert(
            title: String(localized: "QUIT WHILE CONVERTING?"),
            message: String(localized: "Unfinished conversions restart from the beginning next time. Nothing is lost, and your originals are untouched."),
            confirm: String(localized: "QUIT"), cancel: String(localized: "KEEP GOING"), destructive: true,
            onConfirm: { NSApp.reply(toApplicationShouldTerminate: true) },
            onCancel: { NSApp.reply(toApplicationShouldTerminate: false) }
        )
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.queue.persist()
    }

    /// Finder › Services › Convert with Transcode.
    @objc func convertFiles(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        NSApp.activate()
        if let model { model.open(urls) } else { pendingURLs += urls }
    }
}
