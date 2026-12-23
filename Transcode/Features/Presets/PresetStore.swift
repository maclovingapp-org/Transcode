import Foundation
import Observation
import TranscodeCore
import UniformTypeIdentifiers

/// Built-in presets (bundle JSON, immutable) + the user's presets (Application Support).
@Observable
final class PresetStore {
    private(set) var builtIn: [Preset] = [] { didSet { recompute() } }
    private(set) var user: [Preset] = [] { didSet { recompute() } }
    var capabilities: Capabilities? { didSet { recompute() } }
    /// Presets this Mac can run, grouped — computed once per change instead of on every view update.
    private(set) var available: [Preset] = []
    private(set) var groups: [PresetGroup] = []
    private var byGroup: [PresetGroup: [Preset]] = [:]
    private var byID: [String: Preset] = [:]

    private func recompute() {
        let all = builtIn + user
        byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        available = capabilities.map { caps in all.filter { caps.supports($0) } } ?? all
        byGroup = Dictionary(grouping: available, by: \.group)
        groups = PresetGroup.allCases.filter { !(byGroup[$0] ?? []).isEmpty }
    }

    private var userURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Transcode/UserPresets.json")
    }

    init() {
        builtIn = Self.loadBundled()
        user = (try? Data(contentsOf: userURL)).flatMap { try? PresetFile.decode($0).presets } ?? []
        recompute() // observers don't fire inside init
    }

    /// Loads `Presets/*.json` from the bundle; falls back to the compiled-in catalog.
    static func loadBundled() -> [Preset] {
        let urls = Bundle.main.urls(forResourcesWithExtension: "json", subdirectory: "Presets") ?? []
        var result: [Preset] = []
        let order = PresetGroup.allCases.map(\.rawValue)
        for url in urls.sorted(by: { (order.firstIndex(of: $0.deletingPathExtension().lastPathComponent) ?? 99) < (order.firstIndex(of: $1.deletingPathExtension().lastPathComponent) ?? 99) }) {
            if let data = try? Data(contentsOf: url), let file = try? PresetFile.decode(data) {
                result += file.presets.map { var p = $0; p.isBuiltIn = true; return p }
            }
        }
        return result.isEmpty ? BuiltInPresets.all : result
    }

    var all: [Preset] { builtIn + user }

    func presets(in group: PresetGroup) -> [Preset] { byGroup[group] ?? [] }

    func preset(id: String) -> Preset? { byID[id] }

    func add(_ preset: Preset) {
        var p = preset
        p.group = .myPresets
        p.isBuiltIn = false
        if let i = user.firstIndex(where: { $0.id == p.id }) { user[i] = p } else { user.append(p) }
        save()
    }

    func remove(_ id: String) {
        user.removeAll { $0.id == id }
        save()
    }

    func rename(_ id: String, to name: String) {
        guard let i = user.firstIndex(where: { $0.id == id }) else { return }
        user[i].name = name
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: userURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? PresetFile(presets: user).encoded().write(to: userURL, options: .atomic)
    }

    /// Imports a `.transcodepreset`; imported presets always land in My Presets with fresh ids.
    @discardableResult
    func importFile(_ url: URL) throws -> [Preset] {
        let data = try Data(contentsOf: url)
        let presets = try PresetFile.decode(data).presets.map { p -> Preset in
            var copy = p
            copy.id = "user." + UUID().uuidString.lowercased()
            copy.group = .myPresets
            copy.isBuiltIn = false
            return copy
        }
        presets.forEach(add)
        return presets
    }

    func exportData(_ presets: [Preset]) throws -> Data {
        try PresetFile(presets: presets).encoded()
    }
}
