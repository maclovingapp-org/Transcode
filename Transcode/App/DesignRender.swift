#if DEBUG
import AppKit
import MaclovingAbout
import SwiftUI
import TranscodeCore

/// Debug-only design renders (`-renderDesign`): draws the main window in each main state into PNGs inside the sandbox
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
            let savedGrid = model.settings.gridLayout
            let savedPanel = model.settings.inspectorVisible
            model.settings.gridLayout = false
            model.settings.inspectorVisible = true
            q.items = []
            q.selection = []
            await pause(2)

            render("01-empty", model)
            // The smallest window the app allows.
            renderView("01-empty-narrow", MainWindow().environment(model), size: CGSize(width: 1040, height: 600))

            let first = add(model, "h264-1080p.mp4")
            await waitForAnalysis(model)
            q.selection = [first.id]
            render("02-one-file", model)

            renderView("03-format", FormatSheet().environment(model), size: CGSize(width: 820, height: 620))
            q.sizeMode = .target(25)
            q.refreshAllSummaries()
            await pause(0.5)
            renderView("04-format-size-limit", FormatSheet().environment(model), size: CGSize(width: 820, height: 620))
            q.sizeMode = .quality
            q.refreshAllSummaries()

            model.inspectorTab = .edit
            await pause(0.5)
            render("05-edit-file", model)
            model.inspectorTab = .details

            _ = add(model, "hevc-10bit-hlg.mov")
            _ = add(model, "audio.m4a")
            await waitForAnalysis(model)
            render("06-three-files", model)
            model.settings.gridLayout = true
            await pause(0.5)
            render("06b-grid", model)
            model.settings.gridLayout = false

            first.status = .running
            first.progress = JobProgress(fraction: 0.62, framesPerSecond: 240, etaSeconds: 4, bytesWritten: 3_400_000)
            for item in q.items.dropFirst() { item.status = .queued }
            q.setRunningForRender(true)
            await pause(0.5)
            render("07-converting", model)
            model.settings.gridLayout = true
            await pause(0.5)
            render("07b-converting-grid", model)
            // One audio file on its own.
            let all = q.items
            if let audio = all.last {
                q.items = [audio]
                q.selection = [audio.id]
                audio.status = .running
                audio.progress = JobProgress(fraction: 0.23, framesPerSecond: 0, etaSeconds: 35, bytesWritten: 1_900_000)
                await pause(0.5)
                render("07c-converting-audio", model)
                model.settings.gridLayout = false
                audio.status = .paused
                await pause(0.5)
                render("07d-paused-audio", model)
                audio.status = .queued
                audio.progress = nil
                q.items = all
                q.selection = [first.id]
            }
            model.settings.gridLayout = false
            model.sidebarSelection = .presets
            await pause(0.5)
            render("07e-converting-elsewhere", model)
            model.sidebarSelection = .queue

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
            q.setRunningForRender(false)
            q.selection = [first.id]
            await pause(0.5)
            render("08-done", model)
            model.settings.gridLayout = true
            await pause(0.5)
            render("08a-done-grid", model)
            model.settings.gridLayout = false

            model.sidebarSelection = .completed
            await pause(0.5)
            render("08b-finished", model)
            model.sidebarSelection = .presets
            await pause(0.5)
            render("08c-presets", model)
            model.sidebarSelection = .queue

            renderView("09-capabilities", CapabilitiesView(inSheet: true).environment(model), size: CGSize(width: 640, height: 700))

            for pane in SettingsView.Pane.allCases {
                renderView("10-settings-\(pane.rawValue.lowercased())", SettingsView(initialPane: pane).environment(model), size: SettingsView.size)
            }

            let about = NSHostingView(rootView: MaclovingAboutView()).fittingSize
            renderView("11-about", MaclovingAboutView(), size: about)

            TranscodeOnboarding.writeSnapshots(to: outputDir.appendingPathComponent("onboarding"), model: model)

            if savedRule != .sameFolder { model.settings.outputRule = savedRule }
            model.settings.gridLayout = savedGrid
            model.settings.inspectorVisible = savedPanel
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
        for appearance in [NSAppearance.Name.darkAqua] {
            let root = view
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: root)
            host.frame = CGRect(origin: .zero, size: size)
            host.appearance = NSAppearance(named: appearance)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: outputDir.appendingPathComponent("\(name).png"))
        }
    }

    /// The main window as it draws on screen, in an offscreen window that is never ordered in.
    private static func render(_ name: String, _ model: AppModel) {
        renderView(name, MainWindow().environment(model), size: CGSize(width: 1240, height: 760))
    }
}
#endif
