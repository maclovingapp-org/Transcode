import Foundation
import Observation
import TranscodeCore

/// User preferences, persisted in UserDefaults. Observable so views update live.
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    enum Concurrency: String, CaseIterable, Identifiable {
        case auto, one, two, four
        var id: String { rawValue }
        var label: String {
            switch self {
            case .auto: "Automatic"
            case .one: "1"
            case .two: "2"
            case .four: "4"
            }
        }
    }

    enum AfterConversion: String, CaseIterable, Identifiable {
        case nothing, revealInFinder, quit
        var id: String { rawValue }
    }

    enum LogLevel: String, CaseIterable, Identifiable {
        case normal, verbose
        var id: String { rawValue }
    }

    var outputRule: OutputRule { didSet { save(outputRule.rawValue, "outputRule") } }
    var namingTemplate: String { didSet { save(namingTemplate, "namingTemplate") } }
    var fixedFolderBookmark: Data? { didSet { save(fixedFolderBookmark, "fixedFolderBookmark") } }
    var fixedFolderPath: String? { didSet { save(fixedFolderPath, "fixedFolderPath") } }
    var confirmedReplaceOriginal: Bool { didSet { save(confirmedReplaceOriginal, "confirmedReplaceOriginal") } }
    var defaultPresetID: String { didSet { save(defaultPresetID, "defaultPresetID") } }
    var afterConversion: AfterConversion { didSet { save(afterConversion.rawValue, "afterConversion") } }
    var playSound: Bool { didSet { save(playSound, "playSound") } }
    var keepAwakeWhileConverting: Bool { didSet { save(keepAwakeWhileConverting, "keepAwakeWhileConverting") } }

    var concurrency: Concurrency { didSet { save(concurrency.rawValue, "concurrency") } }
    var allowSoftwareEncoding: Bool { didSet { save(allowSoftwareEncoding, "allowSoftwareEncoding") } }
    var efficientOnBattery: Bool { didSet { save(efficientOnBattery, "efficientOnBattery") } }
    var coolDownWhenHot: Bool { didSet { save(coolDownWhenHot, "coolDownWhenHot") } }

    var notifyWhenDone: Bool { didSet { save(notifyWhenDone, "notifyWhenDone") } }
    var menuBarQuickDrop: Bool { didSet { save(menuBarQuickDrop, "menuBarQuickDrop") } }
    var logLevel: LogLevel { didSet { save(logLevel.rawValue, "logLevel") } }
    var hasCompletedOnboarding: Bool { didSet { save(hasCompletedOnboarding, "hasCompletedOnboarding") } }
    /// The side panel (file details and per-file settings). Shown by default.
    var inspectorVisible: Bool { didSet { save(inspectorVisible, "showsSidePanel") } }
    var gridLayout: Bool { didSet { save(gridLayout, "gridLayout") } }
    var qualityTier: QualityTier { didSet { save(qualityTier.rawValue, "qualityTier") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        outputRule = OutputRule(rawValue: defaults.string(forKey: "outputRule") ?? "") ?? .sameFolder
        namingTemplate = defaults.string(forKey: "namingTemplate") ?? NamingTemplate.defaultTemplate
        fixedFolderBookmark = defaults.data(forKey: "fixedFolderBookmark")
        fixedFolderPath = defaults.string(forKey: "fixedFolderPath")
        confirmedReplaceOriginal = defaults.bool(forKey: "confirmedReplaceOriginal")
        defaultPresetID = defaults.string(forKey: "defaultPresetID") ?? BuiltInPresets.defaultPresetID
        afterConversion = AfterConversion(rawValue: defaults.string(forKey: "afterConversion") ?? "") ?? .nothing
        playSound = defaults.object(forKey: "playSound") as? Bool ?? true
        keepAwakeWhileConverting = defaults.object(forKey: "keepAwakeWhileConverting") as? Bool ?? true
        concurrency = Concurrency(rawValue: defaults.string(forKey: "concurrency") ?? "") ?? .auto
        allowSoftwareEncoding = defaults.bool(forKey: "allowSoftwareEncoding")
        efficientOnBattery = defaults.object(forKey: "efficientOnBattery") as? Bool ?? true
        coolDownWhenHot = defaults.object(forKey: "coolDownWhenHot") as? Bool ?? true
        notifyWhenDone = defaults.bool(forKey: "notifyWhenDone")
        menuBarQuickDrop = defaults.bool(forKey: "menuBarQuickDrop")
        logLevel = LogLevel(rawValue: defaults.string(forKey: "logLevel") ?? "") ?? .normal
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        inspectorVisible = defaults.object(forKey: "showsSidePanel") as? Bool ?? true
        gridLayout = defaults.object(forKey: "gridLayout") as? Bool ?? true
        qualityTier = QualityTier(rawValue: defaults.string(forKey: "qualityTier") ?? "") ?? .preset
    }

    private func save(_ value: Any?, _ key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    func videoConcurrency(capabilities: Capabilities?) -> Int {
        switch concurrency {
        case .auto: capabilities?.recommendedVideoConcurrency ?? 1
        case .one: 1
        case .two: 2
        case .four: 4
        }
    }

    func resetAll() {
        let domain = Bundle.main.bundleIdentifier ?? "com.transcode.app"
        defaults.removePersistentDomain(forName: domain)
    }
}
