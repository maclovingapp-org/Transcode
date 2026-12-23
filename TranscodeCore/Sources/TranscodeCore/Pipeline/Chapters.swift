import AVFoundation
import CoreMedia
import Foundation

/// Writes chapter markers as a 3GPP timed-text (tx3g) track associated to the video (or audio) track with
/// `chapterList`. This is the layout QuickTime Player, Music/TV and AVFoundation all read, in MOV and MPEG-4.
package enum ChapterWriter {
    package static func formatDescription() -> CMFormatDescription? {
        let ext: [CFString: Any] = [
            kCMTextFormatDescriptionExtension_DisplayFlags: 0,
            kCMTextFormatDescriptionExtension_HorizontalJustification: 0,
            kCMTextFormatDescriptionExtension_VerticalJustification: 0,
            kCMTextFormatDescriptionExtension_BackgroundColor: [
                kCMTextFormatDescriptionColor_Red: 0, kCMTextFormatDescriptionColor_Green: 0,
                kCMTextFormatDescriptionColor_Blue: 0, kCMTextFormatDescriptionColor_Alpha: 255,
            ] as CFDictionary,
            kCMTextFormatDescriptionExtension_DefaultTextBox: [
                kCMTextFormatDescriptionRect_Top: 0, kCMTextFormatDescriptionRect_Left: 0,
                kCMTextFormatDescriptionRect_Bottom: 30, kCMTextFormatDescriptionRect_Right: 400,
            ] as CFDictionary,
            kCMTextFormatDescriptionExtension_DefaultStyle: [
                kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0,
                kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0,
                kCMTextFormatDescriptionStyle_FontSize: 12,
                kCMTextFormatDescriptionStyle_ForegroundColor: [
                    kCMTextFormatDescriptionColor_Red: 0, kCMTextFormatDescriptionColor_Green: 0,
                    kCMTextFormatDescriptionColor_Blue: 0, kCMTextFormatDescriptionColor_Alpha: 255,
                ] as CFDictionary,
            ] as CFDictionary,
            kCMTextFormatDescriptionExtension_FontTable: ["1": "System"] as CFDictionary,
        ]
        var fd: CMFormatDescription?
        CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Text, mediaSubType: kCMTextFormatType_3GText,
                                  extensions: ext as CFDictionary, formatDescriptionOut: &fd)
        return fd
    }

    /// tx3g text sample: 16-bit length then UTF-8 text.
    package static func sample(title: String, start: CMTime, duration: CMTime, format: CMFormatDescription) -> CMSampleBuffer? {
        let utf8 = Array(title.utf8.prefix(1000))
        var bytes: [UInt8] = [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              CMBlockBufferReplaceDataBytes(with: &bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: start, decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }

    /// Chapter samples re-timed into the output timeline (shifted by `offset`, clipped to `[0, duration]`).
    package static func samples(_ chapters: [ChapterInfo], offset: Double, outputDuration: Double, sessionStart: Double,
                        format: CMFormatDescription) -> [CMSampleBuffer] {
        let scale: CMTimeScale = 600
        var shifted: [(String, Double)] = chapters.compactMap { c in
            let s = c.start - offset
            return s < outputDuration - 0.05 ? (c.title, max(0, s)) : nil
        }
        // Collapse chapters that start before the trim point into one at 0.
        if let lastBefore = shifted.lastIndex(where: { $0.1 <= 0 }), lastBefore > 0 {
            shifted.removeFirst(lastBefore)
        }
        guard !shifted.isEmpty else { return [] }
        if shifted[0].1 > 0 { shifted[0].1 = 0 }
        var out: [CMSampleBuffer] = []
        for (i, (title, start)) in shifted.enumerated() {
            let end = i + 1 < shifted.count ? shifted[i + 1].1 : outputDuration
            guard end > start else { continue }
            if let s = sample(title: title, start: CMTime(seconds: start + sessionStart, preferredTimescale: scale),
                              duration: CMTime(seconds: end - start, preferredTimescale: scale), format: format) {
                out.append(s)
            }
        }
        return out
    }
}
