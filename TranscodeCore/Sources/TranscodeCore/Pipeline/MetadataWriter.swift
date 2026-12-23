import AVFoundation
import Foundation

/// Artist, album, year, comment and cover art as writer metadata, in the keyspace each container's apps read
/// (iTunes atoms for MPEG-4, QuickTime metadata for MOV).
enum MetadataWriter {
    static func items(_ m: MetadataEdits, container: ContainerFormat) -> [AVMetadataItem] {
        let iTunes = container.isMPEG4Family
        var out: [AVMetadataItem] = []
        func add(_ value: (any NSCopying & NSObjectProtocol)?, _ itunes: AVMetadataIdentifier, _ qt: AVMetadataIdentifier, dataType: String? = nil) {
            guard let value else { return }
            let item = AVMutableMetadataItem()
            item.identifier = iTunes ? itunes : qt
            item.value = value
            if let dataType { item.dataType = dataType }
            item.extendedLanguageTag = "und"
            out.append(item)
        }
        func text(_ s: String?) -> NSString? {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s as NSString
        }
        add(text(m.artist), .iTunesMetadataArtist, .quickTimeMetadataArtist)
        add(text(m.album), .iTunesMetadataAlbum, .quickTimeMetadataAlbum)
        add(text(m.year), .iTunesMetadataReleaseDate, .quickTimeMetadataYear)
        add(text(m.comment), .iTunesMetadataUserComment, .quickTimeMetadataComment)
        if let art = m.artwork {
            let png = art.starts(with: [0x89, 0x50, 0x4E, 0x47])
            add(art as NSData, .iTunesMetadataCoverArt, .quickTimeMetadataArtwork,
                dataType: (png ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String)
        }
        return out
    }
}
