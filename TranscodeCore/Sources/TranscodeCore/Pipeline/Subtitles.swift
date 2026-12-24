import AVFoundation
import CoreImage
import CoreMedia
import CoreText
import Foundation

public struct SubtitleCue: Sendable, Hashable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public enum SubtitleParser {
    /// Parses SubRip (.srt) or WebVTT (.vtt).
    public static func parse(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timingIndex].components(separatedBy: "-->")
            guard parts.count == 2, let start = parseTime(parts[0]),
                  let end = parseTime(parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ").first ?? "")
            else { continue }
            let body = lines[(timingIndex + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: max(end, start + 0.01), text: stripTags(body)))
        }
        return cues.sorted { $0.start < $1.start }
    }

    public static func parse(url: URL) throws -> [SubtitleCue] {
        let data = try Data(contentsOf: url)
        return parse(decode(data))
    }

    /// UTF-8, UTF-16 with a byte-order mark, or else the Windows Western encoding many older .srt files use.
    static func decode(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16) { return s }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    static func parseTime(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let comps = s.split(separator: ":").map(String.init)
        guard comps.count >= 2 else { return nil }
        var total = 0.0
        for c in comps {
            guard let v = Double(c) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    static func stripTags(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)
    }

    /// Reads cues from an embedded tx3g / QuickTime text track.
    public static func readEmbedded(asset: AVAsset, trackID: Int32) async throws -> [SubtitleCue] {
        guard let track = try await asset.loadTrack(withTrackID: trackID) else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out)
        guard reader.startReading() else { return [] }
        var cues: [SubtitleCue] = []
        while let s = out.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(s).seconds
            let dur = CMSampleBufferGetDuration(s).seconds
            guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 2 else { continue }
            var bytes = [UInt8](repeating: 0, count: length)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes)
            let textLen = Int(bytes[0]) << 8 | Int(bytes[1])
            guard textLen > 0, textLen + 2 <= length else { continue }
            let text = String(decoding: bytes[2..<(2 + textLen)], as: UTF8.self)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cues.append(SubtitleCue(start: pts, end: pts + (dur.isFinite ? dur : 2), text: text))
            }
        }
        return cues
    }
}

/// Builds 3GPP timed text (tx3g) samples for soft subtitles in MP4/MOV.
package enum TX3G {
    package static func formatDescription(width: Int, height: Int) -> CMFormatDescription? {
        let fontSize = max(16, height / 18)
        let ext: [CFString: Any] = [
            kCMTextFormatDescriptionExtension_DisplayFlags: 0,
            kCMTextFormatDescriptionExtension_BackgroundColor: [
                kCMTextFormatDescriptionColor_Red: 0, kCMTextFormatDescriptionColor_Green: 0,
                kCMTextFormatDescriptionColor_Blue: 0, kCMTextFormatDescriptionColor_Alpha: 0,
            ] as CFDictionary,
            kCMTextFormatDescriptionExtension_DefaultTextBox: [
                kCMTextFormatDescriptionRect_Top: 0, kCMTextFormatDescriptionRect_Left: 0,
                kCMTextFormatDescriptionRect_Bottom: height, kCMTextFormatDescriptionRect_Right: width,
            ] as CFDictionary,
            kCMTextFormatDescriptionExtension_DefaultStyle: [
                kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0,
                kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0,
                kCMTextFormatDescriptionStyle_FontSize: fontSize,
                kCMTextFormatDescriptionStyle_ForegroundColor: [
                    kCMTextFormatDescriptionColor_Red: 255, kCMTextFormatDescriptionColor_Green: 255,
                    kCMTextFormatDescriptionColor_Blue: 255, kCMTextFormatDescriptionColor_Alpha: 255,
                ] as CFDictionary,
            ] as CFDictionary,
            kCMTextFormatDescriptionExtension_HorizontalJustification: 1,
            kCMTextFormatDescriptionExtension_VerticalJustification: -1,
            kCMTextFormatDescriptionExtension_FontTable: ["1": "Sans-Serif"] as CFDictionary,
        ]
        var fd: CMFormatDescription?
        CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Subtitle, mediaSubType: kCMTextFormatType_3GText,
                                  extensions: ext as CFDictionary, formatDescriptionOut: &fd)
        return fd
    }

    package static func sample(text: String, start: CMTime, duration: CMTime, format: CMFormatDescription) -> CMSampleBuffer? {
        let utf8 = Array(text.utf8.prefix(65_000))
        var bytes: [UInt8] = [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              CMBlockBufferReplaceDataBytes(with: &bytes, blockBuffer: block, offsetIntoDestination: 0,
                                            dataLength: bytes.count) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: start, decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }

    /// Contiguous samples (empty ones fill gaps), as tx3g requires.
    package static func samples(for cues: [SubtitleCue], duration: Double, offset: Double, format: CMFormatDescription) -> [CMSampleBuffer] {
        var out: [CMSampleBuffer] = []
        var t = 0.0
        let scale: CMTimeScale = 1000
        func time(_ s: Double) -> CMTime { CMTime(seconds: s + offset, preferredTimescale: scale) }
        for cue in cues {
            let start = max(cue.start, t)
            let end = min(cue.end, duration)
            guard end > start else { continue }
            if start > t + 0.001, let gap = sample(text: "", start: time(t), duration: CMTime(seconds: start - t, preferredTimescale: scale), format: format) {
                out.append(gap)
            }
            if let s = sample(text: cue.text, start: time(start), duration: CMTime(seconds: end - start, preferredTimescale: scale), format: format) {
                out.append(s)
            }
            t = end
        }
        if duration > t + 0.001, let tail = sample(text: "", start: time(t), duration: CMTime(seconds: duration - t, preferredTimescale: scale), format: format) {
            out.append(tail)
        }
        return out
    }
}

/// Renders cues into cached CIImage overlays for burn-in (Core Text → GPU composite).
final class SubtitleRenderer: @unchecked Sendable {
    let cues: [SubtitleCue]
    let style: SubtitleStyle
    let width: Int
    let height: Int
    private var cache: [Int: CIImage] = [:]
    private var cursor = 0
    private let lock = NSLock()

    init(cues: [SubtitleCue], style: SubtitleStyle, width: Int, height: Int) {
        self.cues = cues
        self.style = style
        self.width = width
        self.height = height
    }

    /// Overlay for a frame time, or nil when nothing is on screen.
    func overlay(at time: Double) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        guard !cues.isEmpty else { return nil }
        if cursor >= cues.count || cues[cursor].start > time { cursor = 0 }
        while cursor < cues.count && cues[cursor].end <= time { cursor += 1 }
        guard cursor < cues.count, cues[cursor].start <= time else { return nil }
        if let img = cache[cursor] { return img }
        let img = render(cues[cursor].text)
        // Keep the cache tiny: only the current cue's neighbours matter.
        if cache.count > 8 { cache.removeAll() }
        cache[cursor] = img
        return img
    }

    private func render(_ text: String) -> CIImage? {
        let fontSize = CGFloat(style.relativeSize) * CGFloat(height)
        let font = CTFontCreateWithName(style.fontName as CFString, fontSize, nil)
        let color = cgColor(hex: style.textColorHex) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        var alignment = CTTextAlignment.center
        let para = withUnsafeBytes(of: &alignment) { raw in
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: raw.baseAddress!)
            return CTParagraphStyleCreate(&setting, 1)
        }
        func attributed(fill: CGColor, stroke: CGColor? = nil, strokeWidth: Double = 0) -> CFAttributedString {
            var attrs: [CFString: Any] = [
                kCTFontAttributeName: font, kCTForegroundColorAttributeName: fill, kCTParagraphStyleAttributeName: para,
            ]
            if let stroke {
                attrs[kCTStrokeColorAttributeName] = stroke
                attrs[kCTStrokeWidthAttributeName] = strokeWidth
            }
            return CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)
        }
        let maxWidth = CGFloat(width) * 0.86
        let framesetter = CTFramesetterCreateWithAttributedString(attributed(fill: color))
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil,
                                                               CGSize(width: maxWidth, height: .greatestFiniteMagnitude), nil)
        let pad = fontSize * 0.35
        let boxW = Int(ceil(fit.width + pad * 2)), boxH = Int(ceil(fit.height + pad * 2))
        guard boxW > 0, boxH > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: boxW, height: boxH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        if style.backgroundBox {
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.6))
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: boxW, height: boxH), cornerWidth: pad, cornerHeight: pad, transform: nil))
            ctx.fillPath()
        }
        let path = CGPath(rect: CGRect(x: pad, y: pad, width: fit.width + 1, height: fit.height), transform: nil)
        if style.outlineWidth > 0 && !style.backgroundBox {
            let black = CGColor(gray: 0, alpha: 1)
            let sf = CTFramesetterCreateWithAttributedString(attributed(fill: black, stroke: black, strokeWidth: style.outlineWidth * 100))
            CTFrameDraw(CTFramesetterCreateFrame(sf, CFRange(), path, nil), ctx)
        }
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), path, nil), ctx)
        guard let cg = ctx.makeImage() else { return nil }
        let x = (CGFloat(width) - CGFloat(boxW)) / 2
        let margin = CGFloat(style.bottomMargin) * CGFloat(height)
        let y = style.position == .bottom ? margin : CGFloat(height) - margin - CGFloat(boxH)
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: x.rounded(), y: y.rounded()))
    }
}

func cgColor(hex: String) -> CGColor? {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
    return CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}
