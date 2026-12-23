import AudioToolbox
import Foundation
import ImageIO

/// Rewraps already-encoded media into containers AVFoundation can't write (FLAC, Ogg Opus, Matroska), copying the
/// compressed packets untouched. Every writer streams: memory use doesn't grow with the file.
public enum ContainerRewriter {
    static let vendor = "Transcode"

    /// Vorbis comment block (FLAC VORBIS_COMMENT body, OpusTags after the magic): little-endian lengths.
    static func vorbisComment(_ entries: [String]) -> Data {
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        let v = Data(vendor.utf8)
        var d = le32(v.count) + v + le32(entries.count)
        for e in entries {
            let u = Data(e.utf8)
            d += le32(u.count) + u
        }
        return d
    }

    /// FLAC PICTURE block body (also the payload of Ogg's METADATA_BLOCK_PICTURE), type 3 = front cover.
    static func pictureBlock(_ image: Data, mime: String) -> Data {
        func be32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).bigEndian) { Data($0) } }
        var width = 0, height = 0, depth = 0
        if let src = CGImageSourceCreateWithData(image as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            width = p[kCGImagePropertyPixelWidth] as? Int ?? 0
            height = p[kCGImagePropertyPixelHeight] as? Int ?? 0
            let bits = p[kCGImagePropertyDepth] as? Int ?? 8
            depth = bits * ((p[kCGImagePropertyHasAlpha] as? Bool ?? false) ? 4 : 3)
        }
        let m = Data(mime.utf8)
        return be32(3) + be32(m.count) + m + be32(0) + be32(width) + be32(height) + be32(depth) + be32(0) + be32(image.count) + image
    }
}

/// Packet-by-packet reads from a Core Audio file (CAF) with AudioToolbox.
final class CAFPacketReader {
    let format: AudioStreamBasicDescription
    let cookie: Data
    let packetCount: Int64
    /// Priming / valid / remainder frames, when the file states them.
    let packetTable: AudioFilePacketTableInfo?
    private let file: AudioFileID
    private let maxPacketSize: Int

    init(url: URL, expecting formatID: AudioFormatID, name: String) throws {
        var f: AudioFileID?
        let st = AudioFileOpenURL(url as CFURL, .readPermission, 0, &f)
        guard st == noErr, let f else { throw TranscodeError.readerFailed("couldn't open the audio file (\(st))") }
        file = f
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioFileGetProperty(f, kAudioFilePropertyDataFormat, &size, &asbd)
        format = asbd
        guard asbd.mFormatID == formatID else {
            AudioFileClose(f)
            throw TranscodeError.invalidSettings("the source audio isn't \(name)")
        }
        var count: UInt64 = 0
        size = 8
        AudioFileGetProperty(f, kAudioFilePropertyAudioDataPacketCount, &size, &count)
        packetCount = Int64(count)
        var table = AudioFilePacketTableInfo()
        size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        packetTable = AudioFileGetProperty(f, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr ? table : nil
        var cookieSize: UInt32 = 0
        var data = Data()
        if AudioFileGetPropertyInfo(f, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr, cookieSize > 0 {
            data = Data(count: Int(cookieSize))
            data.withUnsafeMutableBytes { _ = AudioFileGetProperty(f, kAudioFilePropertyMagicCookieData, &cookieSize, $0.baseAddress!) }
        }
        cookie = data
        var maxSize: UInt32 = 0
        size = 4
        if AudioFileGetProperty(f, kAudioFilePropertyPacketSizeUpperBound, &size, &maxSize) != noErr || maxSize == 0 {
            AudioFileGetProperty(f, kAudioFilePropertyMaximumPacketSize, &size, &maxSize)
        }
        maxPacketSize = Int(max(maxSize, 1024))
    }

    deinit { AudioFileClose(file) }

    /// Calls `body` with every packet in order (and its frame count when the file records one per packet).
    func forEachPacket(control: JobControl?, _ body: (Data, Int) throws -> Void) throws {
        let batch = 256
        var buffer = Data(count: maxPacketSize * batch)
        var descs = [AudioStreamPacketDescription](repeating: .init(), count: batch)
        var next: Int64 = 0
        while next < packetCount {
            try control?.checkpoint()
            var bytes = UInt32(buffer.count)
            var n = UInt32(min(Int64(batch), packetCount - next))
            let st = buffer.withUnsafeMutableBytes { raw in
                AudioFileReadPacketData(file, false, &bytes, &descs, next, &n, raw.baseAddress)
            }
            guard st == noErr || st == kAudioFileEndOfFileError, n > 0 else {
                if n == 0 && st == noErr { break }
                throw TranscodeError.readerFailed("couldn't read audio packet \(next) (\(st))")
            }
            for i in 0..<Int(n) {
                let d = descs[i]
                let start = Int(d.mStartOffset)
                let length = Int(d.mDataByteSize)
                try body(buffer.subdata(in: start..<(start + length)), Int(d.mVariableFramesInPacket))
            }
            next += Int64(n)
        }
    }
}
