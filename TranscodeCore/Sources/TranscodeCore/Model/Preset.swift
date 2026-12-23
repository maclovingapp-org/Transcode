import Foundation
import UniformTypeIdentifiers

public enum PresetGroup: String, Codable, Sendable, CaseIterable, Hashable {
    case recommended, appleDevices, webSocial, professional, audio, images, myPresets

    public var displayName: String {
        switch self {
        case .recommended: "Recommended"
        case .appleDevices: "Apple Devices"
        case .webSocial: "Web & Social"
        case .professional: "Professional"
        case .audio: "Audio"
        case .images: "Images"
        case .myPresets: "My Presets"
        }
    }

    public var symbol: String {
        switch self {
        case .recommended: "star"
        case .appleDevices: "iphone"
        case .webSocial: "globe"
        case .professional: "film.stack"
        case .audio: "waveform"
        case .images: "photo"
        case .myPresets: "person.crop.circle"
        }
    }
}

public struct Preset: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var group: PresetGroup
    /// SF Symbol name.
    public var icon: String
    /// One human sentence.
    public var summary: String
    public var settings: EncodeSettings
    /// Capabilities this preset needs; used to hide presets this Mac can't run.
    public var requirements: [Requirement] = []
    public var isBuiltIn: Bool = true

    public enum Requirement: String, Codable, Sendable, Hashable {
        case hardwareAV1Encoder
        case hevc422Encoder
        case opusInCAF
        case flacInCAF
    }

    public init(
        id: String,
        name: String,
        group: PresetGroup,
        icon: String,
        summary: String,
        settings: EncodeSettings,
        requirements: [Requirement] = [],
        isBuiltIn: Bool = true
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.icon = icon
        self.summary = summary
        self.settings = settings
        self.requirements = requirements
        self.isBuiltIn = isBuiltIn
    }

    /// Which kinds of inputs this preset accepts.
    public var acceptedInputs: Set<MediaKind> {
        switch settings.kind {
        case .video, .animation, .imageSequence, .frame, .contactSheet: [.video]
        case .audio: [.video, .audio]
        case .image, .pdf: [.image]
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, group, icon, summary, settings, requirements, isBuiltIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        group = try c.decodeIfPresent(PresetGroup.self, forKey: .group) ?? .myPresets
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "film"
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        let raw = try c.decodeIfPresent(JSONValue.self, forKey: .settings) ?? .object([:])
        settings = try LenientJSON.decode(EncodeSettings.self, from: raw, defaults: EncodeSettings())
        requirements = try c.decodeIfPresent([Requirement].self, forKey: .requirements) ?? []
        isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
    }

    public func duplicatedForEditing(named newName: String? = nil) -> Preset {
        var copy = self
        copy.id = "user." + UUID().uuidString.lowercased()
        copy.name = newName ?? "\(name) copy"
        copy.group = .myPresets
        copy.isBuiltIn = false
        return copy
    }
}

extension UTType {
    /// Exported type for `.transcodepreset` files.
    public static let transcodePreset = UTType(exportedAs: "com.transcode.preset", conformingTo: .json)
}

/// The on-disk format of a `.transcodepreset` file and of bundle preset files.
public struct PresetFile: Codable, Sendable {
    public var formatVersion: Int = 1
    public var presets: [Preset]

    public init(presets: [Preset]) { self.presets = presets }

    public static func decode(_ data: Data) throws -> PresetFile {
        try LenientJSON.decode(PresetFile.self, from: data)
    }

    public func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(self)
    }
}
