import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum MediaAnalyzer {
    /// Extensions neither macOS nor Transcode's own demuxers (`ForeignMedia`) can read. Refused up front with a specific message.
    static let knownUnsupportedContainers: [String: String] = [
        "wmv": "Windows Media (WMV)", "wma": "Windows Media Audio (WMA)", "asf": "ASF", "rm": "RealMedia",
        "rmvb": "RealMedia", "vob": "DVD video (VOB)", "dts": "DTS audio", "thd": "Dolby TrueHD", "ape": "Monkey's Audio",
        "wv": "WavPack", "tta": "TTA audio", "mpc": "Musepack", "vp9": "raw VP9", "ivf": "IVF",
    ]

    static let undecodableCodecs: [String: String] = [
        "vp08": "VP8", "theo": "Theora", "dtsc": "DTS", "dtsh": "DTS-HD", "dtsl": "DTS-HD MA", "mlpa": "Dolby TrueHD",
    ]

    public static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "qt", "3gp", "3g2", "mxf", "mts", "m2ts", "ts", "avi", "dv", "mpg", "mpeg",
                                                      "mkv", "mk3d", "webm", "ogv", "flv", "f4v", "f4p", "f4b"]
    public static let audioExtensions: Set<String> = ["m4a", "aac", "mp3", "wav", "aif", "aiff", "aifc", "caf", "m4b", "ac3", "ec3", "flac", "amr", "mka", "ogg", "oga", "opus", "spx"]
    public static let subtitleExtensions: Set<String> = ["srt", "vtt"]

    /// Quick classification from the file name, used before full analysis.
    public static func guessKind(for url: URL) -> MediaKind {
        let ext = url.pathExtension.lowercased()
        if knownUnsupportedContainers[ext] != nil { return .unsupported }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) { return .video }
            if type.conforms(to: .audio) { return .audio }
            if type.conforms(to: .image) || type.conforms(to: .pdf) { return .image }
        }
        return .unsupported
    }

    public static func isSubtitleSidecar(_ url: URL) -> Bool {
        subtitleExtensions.contains(url.pathExtension.lowercased())
    }

    /// - Parameter progress: called while a foreign container (MKV/WebM) is being prepared, 0…1.
    public static func analyze(_ url: URL, sidecars: [URL] = [], progress: (@Sendable (Double) -> Void)? = nil) async throws -> MediaInfo {
        guard FileManager.default.fileExists(atPath: url.path) else { throw TranscodeError.sourceMissing(url) }
        let ext = url.pathExtension.lowercased()
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        ForeignCodecs.registerSupplementalDecoders()

        if ForeignMedia.isForeign(url) {
            let prepared: ForeignMedia.Prepared
            do {
                prepared = try await ForeignMedia.prepare(url, progress: progress)
            } catch let reason as UnsupportedReason {
                var info = MediaInfo.placeholder(url: url, kind: .unsupported)
                info.fileSize = fileSize
                info.unsupportedReason = reason
                return info
            }
            var info = try await analyze(prepared.url, sidecars: sidecars)
            info.url = url
            info.fileSize = fileSize
            info.containerType = ext.isEmpty ? prepared.formatName.lowercased() : ext
            info.sourceFormat = prepared.formatName
            info.notes = prepared.notes.isEmpty ? nil : prepared.notes
            return info
        }

        if let name = knownUnsupportedContainers[ext] {
            var info = MediaInfo.placeholder(url: url, kind: .unsupported)
            info.fileSize = fileSize
            info.unsupportedReason = UnsupportedReason(code: .unsupportedContainer, detail: name)
            return info
        }

        let guess = guessKind(for: url)
        if guess == .image, let img = analyzeImage(url) {
            var info = MediaInfo.placeholder(url: url, kind: .image)
            info.fileSize = fileSize
            info.image = img
            info.containerType = img.typeIdentifier
            return info
        }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let isReadable: Bool
        let duration: CMTime
        let tracks: [AVAssetTrack]
        do {
            (isReadable, duration, tracks) = try await asset.load(.isReadable, .duration, .tracks)
        } catch {
            var info = MediaInfo.placeholder(url: url, kind: .unsupported)
            info.fileSize = fileSize
            let ns = error as NSError
            info.unsupportedReason = UnsupportedReason(
                code: guess == .unsupported ? .unsupportedContainer : .unreadable,
                detail: guess == .unsupported ? (ext.isEmpty ? "an unknown format" : ".\(ext)") : ns.localizedDescription)
            return info
        }
        if (try? await asset.load(.hasProtectedContent)) == true {
            var info = MediaInfo.placeholder(url: url, kind: .unsupported)
            info.unsupportedReason = UnsupportedReason(code: .protectedContent, detail: "")
            return info
        }

        var info = MediaInfo.placeholder(url: url, kind: .unsupported)
        info.fileSize = fileSize
        info.duration = duration.isNumeric ? duration.seconds : 0

        // Chapter tracks are text tracks referenced with `chap`; they aren't subtitles.
        var chapterTrackIDs: Set<Int32> = []
        for track in tracks where track.mediaType == .video || track.mediaType == .audio {
            if let assoc = try? await track.loadAssociatedTracks(ofType: .chapterList) {
                chapterTrackIDs.formUnion(assoc.map(\.trackID))
            }
        }

        for track in tracks {
            if chapterTrackIDs.contains(track.trackID) { continue }
            let (mediaType, formats) = (track.mediaType, (try? await track.load(.formatDescriptions)) ?? [])
            guard let fd = formats.first else { continue }
            let subtype = CMFormatDescriptionGetMediaSubType(fd).fourCCString
            if let bad = undecodableCodecs[subtype.lowercased()] ?? undecodableCodecs[subtype] {
                info.unsupportedReason = UnsupportedReason(code: .undecodableCodec, detail: bad)
                continue
            }
            switch mediaType {
            case .video:
                if let v = await analyzeVideoTrack(track, fd) { info.video.append(v) }
            case .audio:
                if let a = await analyzeAudioTrack(track, fd) { info.audio.append(a) }
            case .text, .subtitle, .closedCaption:
                let lang = try? await track.load(.languageCode)
                info.subtitles.append(SubtitleTrackInfo(
                    trackID: track.trackID, formatFourCC: subtype, languageCode: lang,
                    displayName: displayLanguage(lang) ?? "Subtitles \(info.subtitles.count + 1)", sidecarURL: nil))
            case .timecode:
                info.hasTimecode = true
            default:
                break
            }
        }

        for sidecar in sidecars where isSubtitleSidecar(sidecar) {
            let lang = sidecarLanguage(sidecar, videoURL: url)
            info.subtitles.append(SubtitleTrackInfo(
                trackID: 0, formatFourCC: sidecar.pathExtension.lowercased(), languageCode: lang,
                displayName: "\(displayLanguage(lang) ?? sidecar.lastPathComponent) (\(sidecar.pathExtension.uppercased()))",
                sidecarURL: sidecar))
        }

        if !info.video.isEmpty {
            info.kind = .video
            info.unsupportedReason = nil
        } else if !info.audio.isEmpty {
            info.kind = .audio
            info.unsupportedReason = nil
        } else if info.unsupportedReason == nil {
            info.unsupportedReason = isReadable
                ? UnsupportedReason(code: .noMediaTracks, detail: "")
                : UnsupportedReason(code: .unsupportedContainer, detail: ext.isEmpty ? "an unknown format" : ".\(ext)")
        }

        info.chapters = await loadChapters(asset)
        info.metadataItemCount = ((try? await asset.load(.metadata)) ?? []).count
        info.containerType = ext
        return info
    }

    static func analyzeVideoTrack(_ track: AVAssetTrack, _ fd: CMFormatDescription) async -> VideoTrackInfo? {
        guard let (naturalSize, transform, fps, minDur, rate) = try? await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration, .estimatedDataRate)
        else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        let ext = (CMFormatDescriptionGetExtensions(fd) as? [String: Any]) ?? [:]
        let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let matrix = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        let depthExt = (ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue
        let subtype = CMFormatDescriptionGetMediaSubType(fd)

        var bitDepth = depthExt ?? 8
        if depthExt == nil, let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
           let hvcC = atoms["hvcC"] as? Data, hvcC.count > 20 {
            // hvcC byte 19/20: bitDepthLumaMinus8 in low 3 bits.
            bitDepth = Int(hvcC[19] & 0x07) + 8
        }
        if VideoCodec.from(codecType: subtype)?.isProRes == true { bitDepth = max(bitDepth, 10) }

        var hdr = HDRFormat.sdr
        if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { hdr = .hdr10 }
        if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { hdr = .hlg }
        if let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
           atoms["dvcC"] != nil || atoms["dvvC"] != nil { hdr = .dolbyVision }
        if hdr.isHDR { bitDepth = max(bitDepth, 10) }

        var par = 1.0
        if let p = ext[kCMFormatDescriptionExtension_PixelAspectRatio as String] as? [String: Any],
           let h = (p[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String] as? NSNumber)?.doubleValue,
           let v = (p[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String] as? NSNumber)?.doubleValue, v > 0 {
            par = h / v
        }
        let fieldCount = (ext[kCMFormatDescriptionExtension_FieldCount as String] as? NSNumber)?.intValue ?? 1
        let hasAlpha = subtype == kCMVideoCodecType_AppleProRes4444 || subtype == kCMVideoCodecType_AppleProRes4444XQ
            || (ext[kCMFormatDescriptionExtension_ContainsAlphaChannel as String] as? Bool ?? false)
        let (rotation, mirrored) = rotationOf(transform)

        let w = Double(naturalSize.width) * par
        let h = Double(naturalSize.height)
        let swap = rotation == 90 || rotation == 270
        let minFrame = minDur.isNumeric ? minDur.seconds : 0
        // One short final frame shouldn't make a clip "variable": require the shortest frame to be 25 % shorter than nominal.
        let isVFR = minFrame > 0 && fps > 0 && (1.0 / minFrame) > Double(fps) * 1.25
        let spatial = ((try? await track.load(.mediaCharacteristics)) ?? []).contains(.containsStereoMultiviewVideo)

        return VideoTrackInfo(
            trackID: track.trackID, codecFourCC: subtype.fourCCString, codec: VideoCodec.from(codecType: subtype),
            encodedWidth: Int(dims.width), encodedHeight: Int(dims.height),
            displayWidth: Int((swap ? h : w).rounded()), displayHeight: Int((swap ? w : h).rounded()),
            rotation: rotation, isMirrored: mirrored,
            transform: [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].map(Double.init),
            nominalFrameRate: Double(fps), minFrameDuration: minFrame, isVariableFrameRate: isVFR,
            estimatedBitrate: Double(rate), bitDepth: bitDepth, hdr: hdr,
            colorPrimaries: primaries, transferFunction: transfer, yCbCrMatrix: matrix,
            pixelAspectRatio: par, isInterlaced: fieldCount == 2, hasAlpha: hasAlpha, isSpatial: spatial)
    }

    static func analyzeAudioTrack(_ track: AVAssetTrack, _ fd: CMFormatDescription) async -> AudioTrackInfo? {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { return nil }
        let rate = (try? await track.load(.estimatedDataRate)) ?? 0
        let lang = try? await track.load(.languageCode)
        let enabled = (try? await track.load(.isEnabled)) ?? true
        let fourcc = asbd.mFormatID.fourCCString
        return AudioTrackInfo(trackID: track.trackID, formatFourCC: fourcc, codecName: audioCodecName(asbd.mFormatID),
                              channels: Int(asbd.mChannelsPerFrame), sampleRate: asbd.mSampleRate,
                              estimatedBitrate: Double(rate), languageCode: lang, isEnabled: enabled)
    }

    public static func audioCodecName(_ id: AudioFormatID) -> String {
        switch id {
        case kAudioFormatMPEG4AAC: "AAC"
        case kAudioFormatMPEG4AAC_HE: "HE-AAC"
        case kAudioFormatMPEG4AAC_HE_V2: "HE-AAC v2"
        case kAudioFormatAppleLossless: "ALAC"
        case kAudioFormatLinearPCM: "PCM"
        case kAudioFormatMPEGLayer3: "MP3"
        case kAudioFormatAC3: "AC-3"
        case kAudioFormatEnhancedAC3: "E-AC-3"
        case kAudioFormatOpus: "Opus"
        case kAudioFormatFLAC: "FLAC"
        case kAudioFormatAMR: "AMR"
        default: id.fourCCString
        }
    }

    /// Clockwise rotation and mirroring from a track transform.
    public static func rotationOf(_ t: CGAffineTransform) -> (Int, Bool) {
        let angle = atan2(Double(t.b), Double(t.a)) * 180 / .pi
        var deg = Int(angle.rounded())
        deg = ((deg % 360) + 360) % 360
        let snapped = [0, 90, 180, 270].min { abs($0 - deg) < abs($1 - deg) } ?? 0
        let det = t.a * t.d - t.b * t.c
        return (snapped, det < 0)
    }

    static func loadChapters(_ asset: AVAsset) async -> [ChapterInfo] {
        let locales = (try? await asset.load(.availableChapterLocales)) ?? []
        let languages = Locale.preferredLanguages + locales.map(\.identifier) + ["und"]
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages)
        else { return [] }
        var chapters: [ChapterInfo] = []
        for (i, g) in groups.enumerated() {
            let titleItem = AVMetadataItem.metadataItems(from: g.items, filteredByIdentifier: .commonIdentifierTitle).first
            let title = (try? await titleItem?.load(.stringValue)) ?? nil
            chapters.append(ChapterInfo(title: title ?? "Chapter \(i + 1)", start: g.timeRange.start.seconds,
                                        duration: g.timeRange.duration.seconds))
        }
        return chapters
    }

    static func analyzeImage(_ url: URL) -> ImageInfo? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(src) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let alpha = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false
        let swap = orientation >= 5
        let aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeDepth) != nil
            || CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeDisparity) != nil
        return ImageInfo(typeIdentifier: type, width: swap ? h : w, height: swap ? w : h,
                         frameCount: CGImageSourceGetCount(src), hasAlpha: alpha, orientation: orientation, hasDepth: aux)
    }

    static func displayLanguage(_ code: String?) -> String? {
        guard let code, !code.isEmpty, code != "und" else { return nil }
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    /// `movie.en.srt` → "en".
    static func sidecarLanguage(_ sidecar: URL, videoURL: URL) -> String? {
        let base = videoURL.deletingPathExtension().lastPathComponent
        let name = sidecar.deletingPathExtension().lastPathComponent
        guard name.count > base.count + 1, name.hasPrefix(base + ".") else { return nil }
        return String(name.dropFirst(base.count + 1))
    }

    /// Matches sidecar subtitle files to videos with the same base name.
    public static func matchSidecars(_ urls: [URL]) -> (media: [URL], sidecars: [URL: [URL]]) {
        let subs = urls.filter(isSubtitleSidecar)
        let media = urls.filter { !isSubtitleSidecar($0) }
        var map: [URL: [URL]] = [:]
        for m in media where guessKind(for: m) == .video {
            let base = m.deletingPathExtension().lastPathComponent
            let dir = m.deletingLastPathComponent().standardizedFileURL
            let matches = subs.filter {
                $0.deletingLastPathComponent().standardizedFileURL == dir &&
                    ($0.deletingPathExtension().lastPathComponent == base || $0.deletingPathExtension().lastPathComponent.hasPrefix(base + "."))
            }
            if !matches.isEmpty { map[m] = matches }
        }
        return (media, map)
    }
}
