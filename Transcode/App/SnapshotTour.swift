#if DEBUG
import AppKit
import MaclovingOnboarding
import SwiftUI
import TranscodeCore

/// Debug-only design-review tour (`-snapshotTour`): walks the main states and renders Transcode's
/// own windows to PNG inside its sandbox container (tmp/Snapshots). It never captures the screen
/// and never synthesises input.
@MainActor
enum SnapshotTour {
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-snapshotTour") }
    static var outputDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Snapshots", isDirectory: true) }
    static var fixtures: URL { FileManager.default.temporaryDirectory.appendingPathComponent("fixtures", isDirectory: true) }

    static func run(_ model: AppModel) {
        Task {
            try? FileManager.default.removeItem(at: outputDir)
            try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            model.settings.outputRule = .sameFolder
            model.settings.inspectorVisible = false
            for i in 0..<6 {
                await pause(1)
                logWindows("t+\(i + 1)s shared=\(NSApplication.shared.windows.count) ordered=\(NSApplication.shared.orderedWindows.count)")
            }

            for dark in [false] {
                let tag = dark ? "dark" : "light"
                NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                model.queue.remove(Set(model.queue.items.map(\.id)))
                model.sidebarSelection = .queue
                await pause(1)
                capture("01-empty-\(tag)")

                let names = ["h264-1080p.mp4", "hevc-10bit-hlg.mov", "rotated-portrait.mov", "rich-2audio-chapters-subs.m4v",
                             "audio.m4a", "image.heic", "unsupported.wmv"]
                model.queue.add(urls: names.map { fixtures.appendingPathComponent($0) })
                await pause(3)
                capture("02-queue-\(tag)")

                if let first = model.queue.items.first {
                    model.queue.selection = [first.id]
                    model.settings.inspectorVisible = true
                    await pause(2.5)
                    capture("03-inspector-\(tag)")
                    model.settings.inspectorVisible = false
                }

                model.queue.sizeMode = .target(25)
                model.queue.refreshAllSummaries()
                await pause(1)
                capture("04-target-size-\(tag)")
                model.queue.sizeMode = .quality
                model.queue.refreshAllSummaries()

                if let bad = model.queue.items.first(where: \.isUnsupported) {
                    model.unsupportedItem = bad
                    await pause(1.2)
                    captureSheet("05-unsupported-\(tag)")
                    model.unsupportedItem = nil
                    await pause(0.6)
                }

                do {
                    let ids = model.queue.items.filter { !$0.isUnsupported }.prefix(3).map(\.id)
                    Task { await model.queue.convert(Array(ids)) }
                    await pause(0.5)
                    capture("06-running-\(tag)")
                    var waited = 0.0
                    while model.queue.hasWork && waited < 60 { await pause(0.5); waited += 0.5 }
                    await pause(1)
                    capture("07-completed-\(tag)")
                    if let done = model.queue.items.first(where: { $0.result != nil }) {
                        model.compareItem = done
                        await pause(2)
                        captureSheet("08-compare-\(tag)")
                        model.compareItem = nil
                        await pause(0.6)
                    }
                }

                for section in [AppModel.SidebarItem.completed, .presets, .library] {
                    model.sidebarSelection = section
                    await pause(1.5)
                    capture("08-\(section.rawValue)-\(tag)")
                    await pause(1.5)
                }
                model.sidebarSelection = .queue

                model.showCapabilities = false
                model.queue.remove(Set(model.queue.items.map(\.id)))
                await pause(0.6)
                model.showCapabilities = true
                await pause(1.5)
                captureSheet("09-capabilities-\(tag)")
                model.showCapabilities = false
                await pause(0.6)
            }

            NSApp.appearance = nil
            TranscodeOnboarding.writeSnapshots(to: outputDir.appendingPathComponent("onboarding"), model: model)
            for dark in [false] {
                render(SettingsView(), size: SettingsView.size, name: "12-settings-\(dark ? "dark" : "light")",
                       model: model, dark: dark)
            }
            try? "done".write(to: outputDir.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private static var mainWindow: NSWindow? {
        NSApp.windows.filter { $0.isVisible && !$0.isSheet && $0.frame.width > 700 }.max { $0.frame.width < $1.frame.width }
    }

    private static func logWindows(_ label: String) {
        let text = NSApp.windows.map { "\($0.identifier?.rawValue ?? "-") '\($0.title)' visible=\($0.isVisible) sheet=\($0.isSheet) \($0.frame)" }
            .joined(separator: "\n")
        let url = outputDir.appendingPathComponent("windows.txt")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + "== \(label)\n" + text + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func capture(_ name: String) {
        guard let w = mainWindow else { logWindows(name); return }
        write(w, name)
    }

    static func captureSheet(_ name: String) {
        guard let sheet = mainWindow?.attachedSheet ?? NSApp.windows.first(where: { $0.isSheet && $0.isVisible }) else { logWindows(name); return }
        write(sheet, name)
    }

    private static func write(_ window: NSWindow, _ name: String) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: outputDir.appendingPathComponent("\(name).png"))
    }

    /// Renders a SwiftUI view into an offscreen window (for sheets/settings pages).
    private static func render<V: View>(_ view: V, size: CGSize, name: String, model: AppModel, dark: Bool = false) {
        let host = NSHostingView(rootView: view.environment(model).frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = host.appearance
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: outputDir.appendingPathComponent("\(name).png"))
    }
}
#endif
