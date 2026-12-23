import AVFoundation
import Foundation

/// Tags written by `ContainerRewriter` (Vorbis comments, Matroska Tags, cover art).
public struct RewrapMetadata: Codable, Sendable, Hashable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var year: String?
    public var comment: String?
    /// JPEG or PNG bytes.
    public var artwork: Data?

    public init(title: String? = nil, artist: String? = nil, album: String? = nil, year: String? = nil,
                comment: String? = nil, artwork: Data? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.year = year
        self.comment = comment
        self.artwork = artwork
    }

    public var isEmpty: Bool {
        [title, artist, album, year, comment].allSatisfy { ($0 ?? "").isEmpty } && artwork == nil
    }

    /// The common metadata of a file AVFoundation can open (missing fields stay nil).
    public static func load(from url: URL) async -> RewrapMetadata {
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.commonMetadata) else { return RewrapMetadata() }
        func string(_ id: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first else { return nil }
            let s = try? await item.load(.stringValue)
            return s?.isEmpty == false ? s : nil
        }
        var m = RewrapMetadata()
        m.title = await string(.commonIdentifierTitle)
        m.artist = await string(.commonIdentifierArtist)
        if m.artist == nil { m.artist = await string(.commonIdentifierCreator) }
        m.album = await string(.commonIdentifierAlbumName)
        if let date = await string(.commonIdentifierCreationDate) { m.year = String(date.prefix(4)) }
        m.comment = await string(.commonIdentifierDescription)
        if let art = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first {
            m.artwork = try? await art.load(.dataValue)
        }
        return m
    }

    /// "KEY=value" Vorbis comment entries (FLAC, Ogg).
    var vorbisEntries: [String] {
        let pairs: [(String, String?)] = [("TITLE", title), ("ARTIST", artist), ("ALBUM", album), ("DATE", year), ("COMMENT", comment)]
        return pairs.compactMap { key, value in
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
            return "\(key)=\(v)"
        }
    }

    var artworkMIMEType: String {
        guard let a = artwork else { return "image/jpeg" }
        return a.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
    }
}
