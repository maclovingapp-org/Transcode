#if DEBUG
import AppKit
import SwiftUI
import TranscodeCore

/// Debug-only design renders (`-renderDesign`): draws the deck in each main state into PNGs inside the sandbox
/// container (tmp/DesignRender). Nothing is put on screen, the saved queue is never loaded or written, and the
/// app exits straight after without running its quit handlers. Fixtures come from `transcodectl fixtures` in
/// the container's tmp/fixtures.
@MainActor
enum DesignRender {
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-renderDesign") }
    static var outputDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("DesignRender", isDirectory: true) }
    static var fixtures: URL { FileManager.default.temporaryDirectory.appendingPathComponent("fixtures", isDirectory: true) }

    static func run(_ model: AppModel) {
        Task {
            try? FileManager.default.removeItem(at: outputDir)
            try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            let q = model.queue
            // "Next to the original" for the renders; the owner's own choice is put back before exiting.
            let savedRule = model.settings.outputRule
            if savedRule != .sameFolder { model.settings.outputRule = .sameFolder }
            q.items = []
            q.selection = []
            await pause(2)

            render("01-empty", model)

            let first = add(model, "h264-1080p.mp4")
            await waitForAnalysis(model)
            q.selection = [first.id]
            render("02-one-file", model)

            model.showFormatSheet = true
            await pause(0.5)
            render("03-format", model)
            q.sizeMode = .target(25)
            q.refreshAllSummaries()
            await pause(0.5)
            render("04-format-size-limit", model)
            q.sizeMode = .quality
            q.refreshAllSummaries()
            model.showFormatSheet = false

            model.showSaveTo = true
            await pause(0.5)
            render("05-save-to", model)
            model.showSaveTo = false

            _ = add(model, "hevc-10bit-hlg.mov")
            _ = add(model, "audio.m4a")
            await waitForAnalysis(model)
            render("06-three-files", model)

            first.status = .running
            first.progress = JobProgress(fraction: 0.62, framesPerSecond: 240, etaSeconds: 4, bytesWritten: 3_400_000)
            for item in q.items.dropFirst() { item.status = .queued }
            await pause(0.5)
            render("07-converting", model)

            for item in q.items {
                let base = item.primaryURL.deletingPathExtension().lastPathComponent
                let ext = q.outputPreview(item)?.fileName.split(separator: ".").last.map(String.init) ?? "mov"
                let out = item.primaryURL.deletingLastPathComponent().appendingPathComponent("\(base) (Transcode).\(ext)")
                let inBytes = item.info?.fileSize ?? 1_000_000
                item.progress = nil
                item.result = JobResult(outputURL: out, outputBytes: inBytes * 45 / 100, mediaDuration: item.info?.duration ?? 2,
                                        summary: item.planSummary ?? "")
                item.status = .done
            }
            q.selection = [first.id]
            await pause(0.5)
            render("08-done", model)

            model.sidebarSelection = .completed
            await pause(0.5)
            render("08b-history", model)
            model.sidebarSelection = .presets
            await pause(0.5)
            render("08c-presets", model)
            model.sidebarSelection = .queue

            model.showCapabilities = true
            await pause(1.5)
            render("09-capabilities", model)
            model.showCapabilities = false

            for pane in SettingsView.Pane.allCases {
                let settings = SettingsView(initialPane: pane)
                    .overlay(alignment: .topLeading) { WindowKeys().padding(.leading, 18).padding(.top, 16) }
                    .environment(model)
                renderView("10-settings-\(pane.rawValue.lowercased())", settings, size: SettingsView.size)
            }

            TranscodeOnboarding.writeSnapshots(to: outputDir.appendingPathComponent("onboarding"), model: model)

            if savedRule != .sameFolder { model.settings.outputRule = savedRule }
            try? "done".write(to: outputDir.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
            exit(0)
        }
    }

    private static func add(_ model: AppModel, _ name: String) -> JobItem {
        let url = fixtures.appendingPathComponent(name)
        let item = JobItem(sources: [url], kind: MediaAnalyzer.guessKind(for: url))
        model.queue.items.append(item)
        model.queue.analyze(item)
        return item
    }

    private static func waitForAnalysis(_ model: AppModel) async {
        var waited = 0.0
        while model.queue.items.contains(where: \.isAnalyzing) && waited < 20 { await pause(0.25); waited += 0.25 }
        await pause(1) // thumbnails
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// Any view, offscreen, at 2×.
    private static func renderView<V: View>(_ name: String, _ view: V, size: CGSize) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: outputDir.appendingPathComponent("\(name).png"))
    }

    /// The deck exactly as the main window draws it, in an offscreen window that is never ordered in.
    private static func render(_ name: String, _ model: AppModel) {
        let size = Deck.Size.window
        let deck = VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                DeckScreen().frame(maxWidth: .infinity, maxHeight: .infinity)
                DeckTopKeys()
            }
            KeyRow().frame(height: Deck.Size.keyRowHeight)
        }
        .frame(width: size.width, height: size.height)
        .background(Deck.body)
        .foregroundStyle(Deck.ink)
        .deckControls()
        .overlay { DeckOverlayHost().deckControls() } // sheets and alerts get the deck's mono type and keys too
        .environment(model)
        let host = NSHostingView(rootView: deck)
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: outputDir.appendingPathComponent("\(name).png"))
    }
}
#endif
