import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Maps container codec IDs (Matroska "V_…"/"A_…"/"S_…") to Core Media format descriptions that Apple's decoders
/// and AVAssetWriter understand.
enum ForeignCodecs {
    // MARK: Video

    struct Video {
        var format: CMVideoFormatDescription
        var codec: CMVideoCodecType
        /// H.264/HEVC/MPEG-4 can reorder frames, so decode timestamps must be rebuilt from presentation order.
        var reorders: Bool
    }

    /// Codecs whose decoder configuration must come from the container (no in-band fallback).
    static func needsConfig(_ codecID: String) -> Bool {
        ["V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC", "V_AV1"].contains(codecID)
    }

    /// Video codecs whose frames can be stored out of presentation order (B-frames).
    static func mayReorder(_ codecID: String) -> Bool {
        ["V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC", "V_MPEG4/ISO/ASP", "V_MPEG4/ISO/SP", "V_MPEG4/ISO/AP"].contains(codecID)
    }

    /// Video codec IDs that need the first keyframe to build their configuration.
    static func needsFirstFrame(_ codecID: String) -> Bool { codecID == "V_VP9" }

    static func video(_ t: ForeignTrack, firstFrame: Data?) -> Result<Video, Unsupported> {
        // Beyond what any decoder takes, and small enough that the arithmetic below can't overflow.
        guard t.width <= 65536, t.height <= 65536 else { return .failure(.init("video with an impossible frame size")) }
        var atoms: [String: Data] = [:]
        let codec: CMVideoCodecType
        var reorders = false
        switch t.codecID {
        case "V_MPEG4/ISO/AVC":
            guard let cp = t.codecPrivate, cp.count > 6 else { return .failure(.init("H.264 video without configuration")) }
            codec = kCMVideoCodecType_H264
            atoms["avcC"] = cp
            reorders = true
        case "V_MPEGH/ISO/HEVC":
            guard let cp = t.codecPrivate, cp.count > 22 else { return .failure(.init("HEVC video without configuration")) }
            codec = kCMVideoCodecType_HEVC
            atoms["hvcC"] = cp
            reorders = true
        case "V_AV1":
            guard let cp = t.codecPrivate, cp.count >= 4 else { return .failure(.init("AV1 video without configuration")) }
            codec = kCMVideoCodecType_AV1
            atoms["av1C"] = cp
        case "V_VP9":
            guard let frame = firstFrame, let vpcC = vp9Config(frame, track: t) else {
                return .failure(.init("VP9 video (unreadable stream header)"))
            }
            codec = kCMVideoCodecType_VP9
            atoms["vpcC"] = vpcC
        case "V_PRORES":
            guard let cp = t.codecPrivate, cp.count >= 4 else { return .failure(.init("ProRes video without a type")) }
            codec = cp.prefix(4).reduce(0) { $0 << 8 | CMVideoCodecType($1) }
        case "V_MJPEG":
            codec = kCMVideoCodecType_JPEG
        case "V_MPEG4/ISO/ASP", "V_MPEG4/ISO/SP", "V_MPEG4/ISO/AP":
            guard let cp = t.codecPrivate, !cp.isEmpty else { return .failure(.init("MPEG-4 video without configuration")) }
            codec = kCMVideoCodecType_MPEG4Video
            atoms["esds"] = esds(objectType: 0x20, streamType: 0x04, config: cp)
            reorders = true
        case "V_VP8": return .failure(.init("VP8 video"))
        case "V_THEORA": return .failure(.init("Theora video"))
        case "V_MPEG1", "V_MPEG2": return .failure(.init(t.codecID == "V_MPEG1" ? "MPEG-1 video" : "MPEG-2 video"))
        case let id where id.hasPrefix("V_REAL"): return .failure(.init("RealVideo"))
        case "V_MS/VFW/FOURCC": return .failure(.init("Video for Windows video"))
        case "V_FLV/SORENSON": return .failure(.init("Sorenson Spark (Flash H.263) video"))
        case "V_FLV/VP6": return .failure(.init("On2 VP6 (Flash) video"))
        case "V_FLV/SCREEN": return .failure(.init("Flash screen video"))
        case let id where id.hasPrefix("V_FLV/") || id.hasPrefix("V_OGG/"): return .failure(.init("an unusual video codec"))
        default: return .failure(.init("\(t.codecID) video"))
        }

        var ext: [CFString: Any] = [:]
        if !atoms.isEmpty {
            ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms as CFDictionary
        }
        if let c = t.colour {
            if let p = c.primaries, let s = CVColorPrimariesGetStringForIntegerCodePoint(Int32(p))?.takeUnretainedValue() {
                ext[kCMFormatDescriptionExtension_ColorPrimaries] = s
            }
            if let tf = c.transfer, let s = CVTransferFunctionGetStringForIntegerCodePoint(Int32(tf))?.takeUnretainedValue() {
                ext[kCMFormatDescriptionExtension_TransferFunction] = s
            }
            if let m = c.matrix, let s = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(m))?.takeUnretainedValue() {
                ext[kCMFormatDescriptionExtension_YCbCrMatrix] = s
            }
            if c.range == 2 { ext[kCMFormatDescriptionExtension_FullRangeVideo] = true }
            if let cll = c.maxCLL, let fall = c.maxFALL, cll > 0 {
                ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] = Data([
                    UInt8(cll >> 8 & 0xFF), UInt8(cll & 0xFF), UInt8(fall >> 8 & 0xFF), UInt8(fall & 0xFF),
                ]) as CFData
            }
        }
        if let dw = t.displayWidth, let dh = t.displayHeight, dw > 0, dh > 0, t.width > 0, t.height > 0 {
            // Pixel aspect ratio = display aspect / storage aspect.
            var h = dw * t.height
            var v = dh * t.width
            let g = gcd(h, v)
            h /= g
            v /= g
            if h != v {
                ext[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                    kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: h,
                    kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: v,
                ] as CFDictionary
            }
        }
        let crop = t.crop
        if crop.top + crop.bottom + crop.left + crop.right > 0, t.width > crop.left + crop.right, t.height > crop.top + crop.bottom {
            ext[kCMFormatDescriptionExtension_CleanAperture] = [
                kCMFormatDescriptionKey_CleanApertureWidth: t.width - crop.left - crop.right,
                kCMFormatDescriptionKey_CleanApertureHeight: t.height - crop.top - crop.bottom,
                kCMFormatDescriptionKey_CleanApertureHorizontalOffset: Double(crop.left - crop.right) / 2,
                kCMFormatDescriptionKey_CleanApertureVerticalOffset: Double(crop.top - crop.bottom) / 2,
            ] as CFDictionary
        }
        if t.interlaced { ext[kCMFormatDescriptionExtension_FieldCount] = 2 }

        var t = t
        if t.width == 0 || t.height == 0, codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC,
           let record = t.codecPrivate, let dims = parameterSetDimensions(codec, record: record) {
            t.width = dims.width
            t.height = dims.height
        }
        guard t.width > 0, t.height > 0 else { return .failure(.init("\(displayName(codec)) video (unknown frame size)")) }
        var fd: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: Int32(t.width), height: Int32(t.height),
                                                    extensions: ext.isEmpty ? nil : ext as CFDictionary, formatDescriptionOut: &fd)
        guard status == noErr, let fd else { return .failure(.init("\(fourCC(codec)) video (bad configuration)")) }
        guard canDecode(fd) else { return .failure(.init("\(displayName(codec)) video (no decoder on this Mac)")) }
        return .success(Video(format: fd, codec: codec, reorders: reorders))
    }

    /// Asks VideoToolbox for a decoder (hardware or software) without decoding anything.
    static func canDecode(_ fd: CMVideoFormatDescription) -> Bool {
        if CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_VP9 { registerSupplementalDecoders() }
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                                  imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        if let session { VTDecompressionSessionInvalidate(session) }
        return status == noErr
    }

    /// VP9 (and AV1 on older systems) decoders ship as "supplemental" decoders that must be registered once.
    static func registerSupplementalDecoders() {
        _ = supplementalRegistration
    }

    private static let supplementalRegistration: Void = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
    }()

    /// Builds a `vpcC` (VPCodecConfigurationRecord, version 1) from the first VP9 keyframe's uncompressed header.
    static func vp9Config(_ frame: Data, track t: ForeignTrack) -> Data? {
        var r = BitReader(frame)
        guard r.read(2) == 2 else { return nil } // frame_marker
        let profileLow = r.read(1)
        let profileHigh = r.read(1)
        let profile = profileHigh << 1 | profileLow
        if profile == 3 { _ = r.read(1) }
        if r.flag() { return nil } // show_existing_frame
        guard r.read(1) == 0 else { return nil } // frame_type must be KEY_FRAME (0)
        _ = r.read(2) // show_frame, error_resilient_mode
        guard r.read(8) == 0x49, r.read(8) == 0x83, r.read(8) == 0x42 else { return nil }
        var bitDepth: UInt32 = 8
        if profile >= 2 { bitDepth = r.flag() ? 12 : 10 }
        let colorSpace = r.read(3)
        var fullRange: UInt32 = 0
        var chroma: UInt32 = 1 // 4:2:0 colocated with luma
        if colorSpace != 7 { // not sRGB
            fullRange = r.read(1)
            if profile == 1 || profile == 3 {
                let sx = r.read(1)
                let sy = r.read(1)
                chroma = sx == 1 && sy == 0 ? 2 : (sx == 0 && sy == 0 ? 3 : 1)
            }
        } else {
            fullRange = 1
            chroma = 3
        }
        let c = t.colour
        let primaries = UInt8(clamping: c?.primaries ?? 1)
        let transfer = UInt8(clamping: c?.transfer ?? 1)
        let matrix = UInt8(clamping: c?.matrix ?? 1)
        if let range = c?.range, range == 2 { fullRange = 1 }
        let pixels = t.width * t.height
        let level: UInt8 = switch pixels {
        case ...(1280 * 720): 31
        case ...(1920 * 1088): 41
        case ...(4096 * 2176): 51
        default: 61
        }
        var w = BitWriter()
        w.write(1, 8) // version
        w.write(0, 24) // flags
        w.write(profile, 8)
        w.write(UInt32(level), 8)
        w.write(bitDepth, 4)
        w.write(chroma, 3)
        w.write(fullRange, 1)
        w.write(UInt32(primaries), 8)
        w.write(UInt32(transfer), 8)
        w.write(UInt32(matrix), 8)
        w.write(0, 16) // codecIntializationDataSize
        return w.finish()
    }

    // MARK: Audio

    struct Audio {
        var asbd: AudioStreamBasicDescription
        var cookie: Data?
        var layout: AudioChannelLayoutTag?
        /// Copy packets as-is into the MOV. Otherwise decode them (stored losslessly as ALAC).
        ///
        /// Only formats without encoder priming are copied. AVAssetWriter always edits the first 2112 samples out of
        /// an AAC track as priming, but Matroska players start at the first sample, so copied AAC would play 44 ms
        /// early; decoding keeps every sample at its Matroska time.
        var passthrough: Bool
        /// Frames per packet when constant (AAC 1024, AC-3 1536, MP3 1152…); 0 when it varies per packet (Opus).
        var framesPerPacket: UInt32
        var name: String
    }

    static func audio(_ t: ForeignTrack) -> Result<Audio, Unsupported> {
        let rate = t.sampleRate > 0 ? t.sampleRate : 48000
        guard rate >= 100, rate <= 1_536_000, t.channels <= 255 else { return .failure(.init("audio with an impossible format")) }
        let ch = UInt32(max(1, t.channels))
        func compressed(_ id: AudioFormatID, frames: UInt32) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(mSampleRate: rate, mFormatID: id, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: frames,
                                        mBytesPerFrame: 0, mChannelsPerFrame: ch, mBitsPerChannel: 0, mReserved: 0)
        }
        let id = t.codecID
        switch id {
        case _ where id.hasPrefix("A_AAC"):
            let asc = t.codecPrivate.flatMap { $0.count >= 2 ? $0 : nil } ?? synthesizeASC(codecID: id, rate: rate, channels: Int(ch))
            let cookie = esds(objectType: 0x40, streamType: 0x05, config: asc)
            var asbd = compressed(kAudioFormatMPEG4AAC, frames: 1024)
            fillFormatInfo(&asbd, cookie: cookie)
            return .success(Audio(asbd: asbd, cookie: cookie, layout: nil, passthrough: false,
                                  framesPerPacket: asbd.mFramesPerPacket == 0 ? 1024 : asbd.mFramesPerPacket, name: "AAC"))
        case "A_AC3":
            return .success(Audio(asbd: compressed(kAudioFormatAC3, frames: 1536), cookie: nil, layout: nil, passthrough: true,
                                  framesPerPacket: 1536, name: "AC-3"))
        case "A_EAC3":
            return .success(Audio(asbd: compressed(kAudioFormatEnhancedAC3, frames: 1536), cookie: nil, layout: nil, passthrough: true,
                                  framesPerPacket: 1536, name: "E-AC-3"))
        case "A_MPEG/L3", "A_MPEG/L2", "A_MPEG/L1":
            let fmt: AudioFormatID = id.hasSuffix("3") ? kAudioFormatMPEGLayer3 : (id.hasSuffix("2") ? kAudioFormatMPEGLayer2 : kAudioFormatMPEGLayer1)
            let frames: UInt32 = id.hasSuffix("1") ? 384 : (id.hasSuffix("3") && rate < 32000 ? 576 : 1152)
            return .success(Audio(asbd: compressed(fmt, frames: frames), cookie: nil, layout: nil, passthrough: false,
                                  framesPerPacket: frames, name: id.hasSuffix("3") ? "MP3" : "MPEG audio"))
        case "A_ALAC":
            guard let cp = t.codecPrivate, !cp.isEmpty else { return .failure(.init("ALAC audio without configuration")) }
            var asbd = compressed(kAudioFormatAppleLossless, frames: 4096)
            fillFormatInfo(&asbd, cookie: cp)
            return .success(Audio(asbd: asbd, cookie: cp, layout: nil, passthrough: false,
                                  framesPerPacket: asbd.mFramesPerPacket == 0 ? 4096 : asbd.mFramesPerPacket, name: "ALAC"))
        case "A_OPUS":
            guard let head = t.codecPrivate, head.count >= 19 else { return .failure(.init("Opus audio without configuration")) }
            var asbd = compressed(kAudioFormatOpus, frames: 0)
            asbd.mSampleRate = 48000
            return .success(Audio(asbd: asbd, cookie: head, layout: nil, passthrough: false, framesPerPacket: 0, name: "Opus"))
        case "A_VORBIS":
            guard let cp = t.codecPrivate, !cp.isEmpty else { return .failure(.init("Vorbis audio without configuration")) }
            let asbd = compressed(AudioFormatID(0x766F_7262), frames: 0) // 'vorb'
            return .success(Audio(asbd: asbd, cookie: cp, layout: nil, passthrough: false, framesPerPacket: 0, name: "Vorbis"))
        case "A_FLAC":
            guard let cp = t.codecPrivate, cp.count > 4 else { return .failure(.init("FLAC audio without configuration")) }
            var asbd = compressed(kAudioFormatFLAC, frames: 0)
            let cookie = flacCookie(cp)
            fillFormatInfo(&asbd, cookie: cookie)
            return .success(Audio(asbd: asbd, cookie: cookie, layout: nil, passthrough: false, framesPerPacket: 0, name: "FLAC"))
        case "A_ALAW", "A_ULAW":
            let asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: id == "A_ALAW" ? kAudioFormatALaw : kAudioFormatULaw, mFormatFlags: 0,
                                                   mBytesPerPacket: ch, mFramesPerPacket: 1, mBytesPerFrame: ch, mChannelsPerFrame: ch,
                                                   mBitsPerChannel: 8, mReserved: 0)
            return .success(Audio(asbd: asbd, cookie: nil, layout: nil, passthrough: false, framesPerPacket: 1, name: "G.711"))
        case "A_PCM/INT/LIT", "A_PCM/INT/BIG", "A_PCM/FLOAT/IEEE":
            let bits = UInt32(t.bitDepth ?? 16)
            guard (1...64).contains(bits) else { return .failure(.init("PCM audio with an impossible bit depth")) }
            var flags: AudioFormatFlags = kAudioFormatFlagIsPacked
            if id == "A_PCM/FLOAT/IEEE" { flags |= kAudioFormatFlagIsFloat } else if bits > 8 { flags |= kAudioFormatFlagIsSignedInteger }
            if id == "A_PCM/INT/BIG" { flags |= kAudioFormatFlagIsBigEndian }
            let bpf = (bits + 7) / 8 * ch
            let asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                                   mBytesPerPacket: bpf, mFramesPerPacket: 1, mBytesPerFrame: bpf,
                                                   mChannelsPerFrame: ch, mBitsPerChannel: bits, mReserved: 0)
            return .success(Audio(asbd: asbd, cookie: nil, layout: nil, passthrough: true, framesPerPacket: 1, name: "PCM"))
        case _ where id.hasPrefix("A_DTS"): return .failure(.init("DTS audio"))
        case "A_TRUEHD", "A_MLP": return .failure(.init("Dolby TrueHD audio"))
        case _ where id.hasPrefix("A_REAL"): return .failure(.init("RealAudio"))
        case "A_TTA1": return .failure(.init("TTA audio"))
        case "A_WAVPACK4": return .failure(.init("WavPack audio"))
        case "A_MS/ACM": return .failure(.init("Windows audio (ACM)"))
        case "A_SPEEX", "A_FLV/SPEEX": return .failure(.init("Speex audio"))
        case "A_FLV/NELLYMOSER": return .failure(.init("Nellymoser audio"))
        case "A_FLV/ADPCM": return .failure(.init("Flash ADPCM audio"))
        case let id where id.hasPrefix("A_FLV/"): return .failure(.init("an unusual audio codec"))
        default: return .failure(.init("\(id) audio"))
        }
    }

    private static func fillFormatInfo(_ asbd: inout AudioStreamBasicDescription, cookie: Data) {
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var filled = asbd
        let status = cookie.withUnsafeBytes { raw in
            AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(raw.count), raw.baseAddress, &size, &filled)
        }
        if status == noErr, filled.mSampleRate > 0, filled.mSampleRate <= 1_536_000, filled.mChannelsPerFrame > 0 { asbd = filled }
    }

    /// Matroska/Ogg FLAC config is "fLaC" + metadata blocks. AudioToolbox wants an MP4 `dfLa` box (size, type,
    /// version/flags, then the STREAMINFO block flagged as the last one).
    static func flacCookie(_ cp: Data) -> Data {
        let blocks = cp.starts(with: [0x66, 0x4C, 0x61, 0x43]) ? Data(cp.dropFirst(4)) : cp
        guard blocks.count >= 38, blocks[blocks.startIndex] & 0x7F == 0 else { return blocks }
        var streamInfo = Data(blocks.prefix(38))
        streamInfo[streamInfo.startIndex] = 0x80
        let size = UInt32(8 + 4 + streamInfo.count)
        var box = withUnsafeBytes(of: size.bigEndian) { Data($0) }
        box.append(Data("dfLa".utf8))
        box.append(contentsOf: [0, 0, 0, 0])
        box.append(streamInfo)
        return box
    }

    /// Display size from H.264/HEVC parameter sets, for containers that don't state it (FLV without metadata).
    static func parameterSetDimensions(_ codec: CMVideoCodecType, record: Data) -> (width: Int, height: Int)? {
        var sets: [Data] = []
        var nalLength = 4
        var c = ByteCursor(record)
        if codec == kCMVideoCodecType_H264 {
            guard c.bytes(4) != nil, let ls = c.u8(), let nsps = c.u8() else { return nil }
            nalLength = Int(ls & 3) + 1
            for _ in 0..<(nsps & 0x1F) { guard let n = c.uint(2), let s = c.bytes(Int(n)) else { return nil }; sets.append(s) }
            guard let npps = c.u8() else { return nil }
            for _ in 0..<npps { guard let n = c.uint(2), let s = c.bytes(Int(n)) else { return nil }; sets.append(s) }
        } else {
            guard c.bytes(21) != nil, let ls = c.u8(), let arrays = c.u8() else { return nil }
            nalLength = Int(ls & 3) + 1
            for _ in 0..<arrays {
                guard c.u8() != nil, let count = c.uint(2) else { return nil }
                for _ in 0..<count { guard let n = c.uint(2), let s = c.bytes(Int(n)) else { return nil }; sets.append(s) }
            }
        }
        guard !sets.isEmpty else { return nil }
        var fd: CMFormatDescription?
        let pointers = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { pointers.forEach { $0.deallocate() } }
        let sizes = sets.map(\.count)
        let status = pointers.map { UnsafePointer($0) }.withUnsafeBufferPointer { ptrs in
            sizes.withUnsafeBufferPointer { lens in
                codec == kCMVideoCodecType_H264
                    ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs.baseAddress!,
                                                                          parameterSetSizes: lens.baseAddress!, nalUnitHeaderLength: Int32(nalLength), formatDescriptionOut: &fd)
                    : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs.baseAddress!,
                                                                          parameterSetSizes: lens.baseAddress!, nalUnitHeaderLength: Int32(nalLength), extensions: nil, formatDescriptionOut: &fd)
            }
        }
        guard status == noErr, let fd else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        return dims.width > 0 ? (Int(dims.width), Int(dims.height)) : nil
    }

    /// AudioSpecificConfig for legacy "A_AAC/MPEG4/LC"-style IDs that carry no CodecPrivate.
    static func synthesizeASC(codecID: String, rate: Double, channels: Int) -> Data {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let index = rates.firstIndex { abs($0 - rate) < 1 } ?? 3
        let object: UInt32 = codecID.hasSuffix("MAIN") ? 1 : codecID.hasSuffix("SSR") ? 3 : codecID.hasSuffix("LTP") ? 4 : 2
        var w = BitWriter()
        w.write(object, 5)
        w.write(UInt32(index), 4)
        w.write(UInt32(min(7, channels)), 4)
        w.write(0, 3)
        return w.finish()
    }

    /// An MPEG-4 ES_Descriptor (the contents of an `esds` box minus version/flags), as Core Media expects for
    /// AAC magic cookies and MPEG-4 video sample descriptions.
    static func esds(objectType: UInt8, streamType: UInt8, config: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: Data) -> Data {
            var d = Data([tag])
            let n = body.count
            d.append(contentsOf: [UInt8(0x80 | (n >> 21 & 0x7F)), UInt8(0x80 | (n >> 14 & 0x7F)), UInt8(0x80 | (n >> 7 & 0x7F)), UInt8(n & 0x7F)])
            d.append(body)
            return d
        }
        let dsi = descriptor(0x05, config)
        var dcd = Data([objectType, streamType << 2 | 1, 0, 0, 0])
        dcd.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // max / average bitrate unknown
        dcd.append(dsi)
        var es = Data([0, 0, 0]) // ES_ID, flags
        es.append(descriptor(0x04, dcd))
        es.append(descriptor(0x06, Data([0x02])))
        var box = Data([0, 0, 0, 0]) // version + flags (Core Media accepts the full box payload for video atoms)
        box.append(descriptor(0x03, es))
        return objectType == 0x40 ? Data(box.dropFirst(4)) : box
    }

    /// Samples in an Opus packet at 48 kHz, from its TOC byte (RFC 6716 §3.1).
    static func opusSamples(_ packet: Data) -> Int {
        guard let toc = packet.first else { return 0 }
        let config = Int(toc >> 3)
        let frameSize: Int = switch config {
        case 0...11: [480, 960, 1920, 2880][config % 4]
        case 12...15: [480, 960][config % 2]
        default: [120, 240, 480, 960][config % 4]
        }
        let frames: Int = switch toc & 3 {
        case 0: 1
        case 1, 2: 2
        default: packet.count > 1 ? Int(packet[packet.startIndex + 1] & 0x3F) : 0
        }
        return frameSize * frames
    }

    // MARK: Subtitles

    enum SubtitleKind { case text, ass, webvtt }

    static func subtitle(_ t: ForeignTrack) -> Result<SubtitleKind, Unsupported> {
        switch t.codecID {
        case "S_TEXT/UTF8", "S_TEXT/ASCII": .success(.text)
        case "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA": .success(.ass)
        case "S_TEXT/WEBVTT", "D_WEBVTT/SUBTITLES", "D_WEBVTT/CAPTIONS", "D_WEBVTT/DESCRIPTIONS": .success(.webvtt)
        case "S_HDMV/PGS": .failure(.init("Blu-ray (PGS) picture subtitles"))
        case "S_VOBSUB": .failure(.init("DVD (VobSub) picture subtitles"))
        case "S_DVBSUB": .failure(.init("DVB picture subtitles"))
        default: .failure(.init("\(t.codecID) subtitles"))
        }
    }

    /// Plain text from one subtitle block: ASS dialogue fields and override tags removed, HTML-ish tags stripped.
    static func subtitleText(_ data: Data, kind: SubtitleKind) -> String {
        var s = String(decoding: data, as: UTF8.self)
        switch kind {
        case .ass:
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let parts = s.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            if parts.count == 9 { s = String(parts[8]) }
            s = s.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
        case .webvtt, .text:
            break
        }
        return SubtitleParser.stripTags(s).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Helpers

    struct Unsupported: Error, Sendable {
        var what: String
        init(_ what: String) { self.what = what }
    }

    static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(1, abs(a)) : gcd(b, a % b) }

    static func fourCC(_ v: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8(v >> $0 & 0xFF) }, encoding: .ascii) ?? "\(v)"
    }

    static func displayName(_ codec: CMVideoCodecType) -> String {
        switch codec {
        case kCMVideoCodecType_H264: "H.264"
        case kCMVideoCodecType_HEVC: "HEVC"
        case kCMVideoCodecType_AV1: "AV1"
        case kCMVideoCodecType_VP9: "VP9"
        case kCMVideoCodecType_MPEG4Video: "MPEG-4"
        case kCMVideoCodecType_JPEG: "Motion JPEG"
        default: fourCC(codec)
        }
    }
}
