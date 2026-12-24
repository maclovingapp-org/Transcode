import Foundation

public enum OutputRule: String, Codable, Sendable, CaseIterable, Hashable {
    /// Next to the source, suffixed. Never overwrites.
    case sameFolder
    /// A folder the user picked (security-scoped bookmark).
    case fixedFolder
    /// Ask for every batch.
    case ask
    /// Write the result under the original name and move the original to the Trash.
    case replaceOriginal
}

public struct OutputDestination: Codable, Sendable, Hashable {
    public var folder: URL
    public var template: String
    public var replaceOriginal: Bool

    public init(folder: URL, template: String = NamingTemplate.defaultTemplate, replaceOriginal: Bool = false) {
        self.folder = folder
        self.template = template
        self.replaceOriginal = replaceOriginal
    }
}

public enum NamingTemplate {
    public static let defaultTemplate = "{name} (Transcode)"
    public static let tokens = ["{name}", "{preset}", "{width}x{height}", "{width}", "{height}", "{date}", "{codec}"]

    public struct Values: Sendable {
        public var name: String
        public var preset: String
        public var width: Int?
        public var height: Int?
        public var codec: String?
        public var date: Date

        public init(name: String, preset: String, width: Int? = nil, height: Int? = nil, codec: String? = nil, date: Date = Date()) {
            self.name = name
            self.preset = preset
            self.width = width
            self.height = height
            self.codec = codec
            self.date = date
        }
    }

    public static func render(_ template: String, _ v: Values) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        var out = template.isEmpty ? defaultTemplate : template
        let size = (v.width != nil && v.height != nil) ? "\(v.width!)x\(v.height!)" : ""
        out = out.replacingOccurrences(of: "{width}x{height}", with: size)
        out = out.replacingOccurrences(of: "{name}", with: v.name)
        out = out.replacingOccurrences(of: "{preset}", with: v.preset)
        out = out.replacingOccurrences(of: "{width}", with: v.width.map(String.init) ?? "")
        out = out.replacingOccurrences(of: "{height}", with: v.height.map(String.init) ?? "")
        out = out.replacingOccurrences(of: "{date}", with: df.string(from: v.date))
        out = out.replacingOccurrences(of: "{codec}", with: v.codec ?? "")
        // Tidy separators left by empty tokens, and strip path characters.
        out = out.replacingOccurrences(of: " ()", with: "").replacingOccurrences(of: " []", with: "")
        out = out.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        out = out.trimmingCharacters(in: .whitespaces)
        if out.hasPrefix(".") { out = "_" + out.dropFirst() }
        return out.isEmpty ? v.name : out
    }

    /// `folder/base.ext`, or `base (2).ext`, `base (3).ext` … if taken. `avoid` is the source, never returned.
    public static func uniqueURL(folder: URL, base: String, ext: String, avoid: URL? = nil) -> URL {
        let fm = FileManager.default
        func candidate(_ n: Int) -> URL {
            // File names are limited to 255 bytes; without this a long name only fails after the whole conversion.
            let suffix = n == 1 ? "" : " (\(n))"
            var short = base
            // Accented letters are stored decomposed (é takes three bytes).
            func bytes(_ s: String) -> Int { s.decomposedStringWithCanonicalMapping.utf8.count }
            while short.count > 1, bytes(short) + suffix.utf8.count + bytes(ext) + 1 > 255 { short.removeLast() }
            let name = short + suffix
            return ext.isEmpty ? folder.appendingPathComponent(name) : folder.appendingPathComponent(name).appendingPathExtension(ext)
        }
        var n = 1
        while true {
            let url = candidate(n)
            let clashesSource = avoid.map { $0.standardizedFileURL.path == url.standardizedFileURL.path } ?? false
            if !clashesSource && !fm.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }
}

public enum AtomicOutput {
    /// Hidden partial file next to the destination. The name is unique, because two jobs running at once can want the
    /// same output name (a.png and a.jpg both becoming a.heic) and must not write into each other's file.
    public static func partialURL(for final: URL) -> URL {
        final.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).transcode-partial")
    }

    /// Verifies we can create files in `folder` (sandbox or permissions). Throws `outputNotWritable`.
    public static func checkWritable(_ folder: URL) throws {
        let probe = folder.appendingPathComponent(".transcode-write-test-\(UUID().uuidString)")
        if FileManager.default.createFile(atPath: probe.path, contents: nil) {
            try? FileManager.default.removeItem(at: probe)
        } else {
            throw TranscodeError.outputNotWritable(folder: folder)
        }
    }

    private static let moveLock = NSLock()

    /// FileManager checks for an existing file and then renames, so two jobs finishing together can replace each other's
    /// output. This asks the file system to refuse instead.
    private static func moveWithoutReplacing(_ from: URL, to: URL) throws {
        try moveLock.withLock {
            let status = from.withUnsafeFileSystemRepresentation { a in
                to.withUnsafeFileSystemRepresentation { b in a.flatMap { a in b.map { renamex_np(a, $0, UInt32(RENAME_EXCL)) } } ?? -1 }
            }
            if status == 0 { return }
            if errno == EEXIST { throw CocoaError(.fileWriteFileExists) }
            // Not every file system (some network shares) knows an exclusive rename.
            try FileManager.default.moveItem(at: from, to: to)
        }
    }

    /// Moves the finished partial into place without ever overwriting an existing file.
    public static func commit(partial: URL, to desired: URL, source: URL?) throws -> URL {
        let fm = FileManager.default
        var final = desired
        if fm.fileExists(atPath: final.path) || (source.map { $0.standardizedFileURL == final.standardizedFileURL } ?? false) {
            final = NamingTemplate.uniqueURL(folder: desired.deletingLastPathComponent(),
                                             base: desired.deletingPathExtension().lastPathComponent,
                                             ext: desired.pathExtension, avoid: source)
        }
        for attempt in 1... {
            do {
                try moveWithoutReplacing(partial, to: final)
                return final
            } catch CocoaError.fileWriteFileExists where attempt < 100 {
                // Another job took the name since the check: use the next free one.
                final = NamingTemplate.uniqueURL(folder: desired.deletingLastPathComponent(),
                                                 base: desired.deletingPathExtension().lastPathComponent,
                                                 ext: desired.pathExtension, avoid: source)
            } catch {
                try? fm.removeItem(at: partial)
                throw TranscodeError.writerFailed(error.localizedDescription)
            }
        }
        return final
    }

    /// Removes stale partial files (from a crash) in a folder.
    public static func cleanStalePartials(in folder: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: []) else { return }
        for url in items where url.lastPathComponent.contains(".transcode-partial") {
            try? fm.removeItem(at: url)
        }
    }

    /// Removes a partial file plus any temp siblings AVAssetWriter created for it (`…partial.sb-XXXX`).
    public static func discard(partial: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: partial)
        let folder = partial.deletingLastPathComponent()
        let prefix = partial.lastPathComponent
        guard let items = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for name in items where name.hasPrefix(prefix) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Replace-original flow: trash the source, then give the output the source's base name. If the second step fails,
    /// the source comes back out of the Trash.
    public static func replaceOriginal(source: URL, with output: URL) throws -> URL {
        let fm = FileManager.default
        var trashed: NSURL?
        try fm.trashItem(at: source, resultingItemURL: &trashed)
        let target = source.deletingPathExtension().appendingPathExtension(output.pathExtension)
        let final = fm.fileExists(atPath: target.path)
            ? NamingTemplate.uniqueURL(folder: target.deletingLastPathComponent(), base: target.deletingPathExtension().lastPathComponent, ext: target.pathExtension)
            : target
        do {
            try fm.moveItem(at: output, to: final)
        } catch {
            if let trashed = trashed as URL? { try? fm.moveItem(at: trashed, to: source) }
            throw error
        }
        return final
    }
}

/// Walks dropped folders for media (respects a depth limit, skips hidden files and package contents).
public enum FileCollector {
    public static func collect(_ urls: [URL], maxDepth: Int = 4) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            if isDir.boolValue && !isPackage {
                out += walk(url, depth: 0, maxDepth: maxDepth)
            } else {
                out.append(url)
            }
        }
        return out
    }

    static func walk(_ folder: URL, depth: Int, maxDepth: Int) -> [URL] {
        guard depth <= maxDepth else { return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var out: [URL] = []
        for item in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let v = try? item.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true && v?.isPackage != true {
                out += walk(item, depth: depth + 1, maxDepth: maxDepth)
            } else if MediaAnalyzer.guessKind(for: item) != .unsupported || MediaAnalyzer.isSubtitleSidecar(item) {
                out.append(item)
            }
        }
        return out
    }
}
