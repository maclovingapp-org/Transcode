import AppKit
import UniformTypeIdentifiers

/// Finder › Quick Actions › Convert with Transcode.
/// Hands the selected files to Transcode through Launch Services, which grants the app sandboxed
/// access to exactly those files — the same as "Open With".
final class QuickActionHandler: NSObject, NSExtensionRequestHandling {
    nonisolated func beginRequest(with context: NSExtensionContext) {
        let providers = (context.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let collected = URLCollector()
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = (item as? URL) ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                    collected.append(url)
                }
                group.leave()
            }
        }
        // The extension context is only touched again once, after all loads finish.
        nonisolated(unsafe) let ctx = context
        group.notify(queue: .main) {
            let urls = collected.urls
            // …/Transcode.app/Contents/PlugIns/TranscodeQuickAction.appex → …/Transcode.app
            let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard !urls.isEmpty else { ctx.completeRequest(returningItems: nil); return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: config) { _, _ in
                ctx.completeRequest(returningItems: nil)
            }
        }
    }
}

private nonisolated final class URLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ url: URL) { lock.lock(); storage.append(url); lock.unlock() }
}
