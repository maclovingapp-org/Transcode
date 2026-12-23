import AppKit
import Foundation
import TranscodeCore

/// Remembers folders the user allowed Transcode to write into (security-scoped bookmarks),
/// and asks — once per folder — when saving next to an original needs it.
@MainActor
final class FolderAccess {
    private let defaults: UserDefaults
    private var active: [String: URL] = [:]
    private let key = "grantedFolderBookmarks"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        restore()
    }

    private var bookmarks: [String: Data] {
        get { defaults.dictionary(forKey: key) as? [String: Data] ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    /// Re-opens every remembered folder (stale ones are dropped).
    private func restore() {
        var kept: [String: Data] = [:]
        for (path, data) in bookmarks {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            active[url.standardizedFileURL.path] = url
            kept[path] = stale ? ((try? url.bookmarkData(options: .withSecurityScope)) ?? data) : data
        }
        bookmarks = kept
    }

    func remember(_ folder: URL) {
        guard let data = try? folder.bookmarkData(options: .withSecurityScope) else { return }
        var b = bookmarks
        b[folder.standardizedFileURL.path] = data
        bookmarks = b
        if active[folder.standardizedFileURL.path] == nil, folder.startAccessingSecurityScopedResource() {
            active[folder.standardizedFileURL.path] = folder
        }
    }

    func forgetAll() {
        for url in active.values { url.stopAccessingSecurityScopedResource() }
        active.removeAll()
        bookmarks = [:]
    }

    var rememberedFolders: [URL] { active.values.sorted { $0.path < $1.path } }

    func canWrite(_ folder: URL) -> Bool {
        (try? AtomicOutput.checkWritable(folder)) != nil
    }

    /// Ensures write access, prompting with an Open panel pointed at the folder if needed.
    func ensureWritable(_ folder: URL, reason: String? = nil) async -> Bool {
        if canWrite(folder) { return true }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = String(localized: "Allow")
        panel.message = reason ?? String(localized: "To save next to your originals, macOS needs you to confirm this folder once. Transcode will remember it.")
        let response = await panel.begin()
        guard response == .OK, let url = panel.url else { return false }
        remember(url)
        return canWrite(folder)
    }

    /// Asks the user to choose any folder (for "Ask" and "Fixed folder" rules).
    func chooseFolder(message: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.message = message
        guard await panel.begin() == .OK, let url = panel.url else { return nil }
        remember(url)
        return url
    }

    /// Resolves a bookmark for a file the user handed us earlier (queue restore).
    static func resolveFileBookmark(_ data: Data) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }

    static func fileBookmark(_ url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}
