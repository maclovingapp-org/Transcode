import Accelerate
import AVFoundation
import CoreMedia
import Foundation

enum AudioPipeline {
    static func channelLayoutData(channels: Int) -> Data? {
        let tag: AudioChannelLayoutTag
        switch channels {
        case 1: tag = kAudioChannelLayoutTag_Mono
        case 2: tag = kAudioChannelLayoutTag_Stereo
        case 6: tag = kAudioChannelLayoutTag_MPEG_5_1_D
        case 8: tag = kAudioChannelLayoutTag_MPEG_7_1_C
        default: tag = kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
        }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    }

    /// Settings for the AVAssetWriterInput encoding the given codec.
    static func outputSettings(codec: AudioCodec, channels: Int, sampleRate: Int, bitrateKbps: Int,
                               container: ContainerFormat) -> [String: Any] {
        var s: [String: Any] = [
            AVFormatIDKey: codec.formatID,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ]
        if let layout = channelLayoutData(channels: channels) { s[AVChannelLayoutKey] = layout }
        switch codec {
        case .aac, .heAAC, .heAACv2, .opus:
            s[AVEncoderBitRateKey] = bitrateKbps * 1000
            if codec == .aac { s[AVEncoderBitRateStrategyKey] = AVAudioBitRateStrategy_LongTermAverage }
        case .alac:
            s[AVEncoderBitDepthHintKey] = 24
        case .flac:
            break // Apple's FLAC encoder rejects a bit-depth hint
        case .pcm16, .pcm24, .pcm32f:
            s[AVLinearPCMBitDepthKey] = codec == .pcm16 ? 16 : (codec == .pcm24 ? 24 : 32)
            s[AVLinearPCMIsFloatKey] = codec == .pcm32f
            s[AVLinearPCMIsBigEndianKey] = container == .aiff
            s[AVLinearPCMIsNonInterleaved] = false
        }
        return s
    }

    /// Decoded float PCM the reader should hand us (it does resampling and downmix).
    static func readerSettings(channels: Int, sampleRate: Int) -> [String: Any] {
        var s: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ]
        if let layout = channelLayoutData(channels: channels) { s[AVChannelLayoutKey] = layout }
        return s
    }

    /// Picks settings the writer accepts, stepping the bitrate down if the encoder rejects it.
    static func acceptedSettings(writer: AVAssetWriter, plan: AudioTrackPlan, container: ContainerFormat) -> [String: Any]? {
        var kbps = plan.bitrateKbps
        let ladder = [320, 256, 192, 160, 128, 96, 80, 64, 48, 40, 32, 24]
        for _ in 0..<14 {
            let s = outputSettings(codec: plan.codec, channels: plan.channels, sampleRate: plan.sampleRate,
                                   bitrateKbps: kbps, container: container)
            if writer.canApply(outputSettings: s, forMediaType: .audio) { return s }
            guard plan.codec.usesBitrate, let next = ladder.first(where: { $0 < kbps }) else { break }
            kbps = next
        }
        // Last resort for multichannel: stereo.
        if plan.channels > 2 {
            var p = plan
            p.channels = 2
            return acceptedSettings(writer: writer, plan: p, container: container)
        }
        return nil
    }

    /// Multiplies interleaved Float32 samples in place.
    static func applyGain(_ sample: CMSampleBuffer, gain: Float) -> CMSampleBuffer {
        guard gain != 1, let block = CMSampleBufferGetDataBuffer(sample) else { return sample }
        var length = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr, CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length)
        else { return sample }
        let count = length / MemoryLayout<Float>.size
        ptr.withMemoryRebound(to: Float.self, capacity: count) { f in
            var g = gain
            vDSP_vsmul(f, 1, &g, f, 1, vDSP_Length(count))
            // Clip to avoid wrap-around in integer encoders.
            var lo: Float = -1, hi: Float = 1
            vDSP_vclip(f, 1, &lo, &hi, f, 1, vDSP_Length(count))
        }
        return sample
    }

    /// Fade in/out ramps on interleaved Float32 samples, in place.
    static func applyFade(_ sample: CMSampleBuffer, plan: EditPlan, sessionStart: Double) {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let fd = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee, asbd.mSampleRate > 0 else { return }
        let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds - sessionStart
        let frames = CMSampleBufferGetNumSamples(sample)
        let total = plan.outputDuration
        // Only buffers that touch a fade need work.
        let end = start + Double(frames) / asbd.mSampleRate
        guard (plan.fadeIn > 0 && start < plan.fadeIn) || (plan.fadeOut > 0 && end > total - plan.fadeOut) else { return }
        var length = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr, CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length) else { return }
        let channels = Int(max(1, asbd.mChannelsPerFrame))
        let count = min(frames, length / (4 * channels))
        ptr.withMemoryRebound(to: Float.self, capacity: count * channels) { f in
            for i in 0..<count {
                let g = Float(plan.fadeGain(at: start + Double(i) / asbd.mSampleRate))
                if g >= 1 { continue }
                for c in 0..<channels { f[i * channels + c] *= g }
            }
        }
    }

    /// Fast audio-only first pass for normalisation. Returns the linear gain to apply.
    static func normalizationGain(asset: AVAsset, track: AVAssetTrack, mode: Normalization,
                                  timeRange: CMTimeRange?, control: JobControl) throws -> Float {
        guard mode != .none else { return 1 }
        let reader = try AVAssetReader(asset: asset)
        if let timeRange { reader.timeRange = timeRange }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings(channels: 2, sampleRate: 48_000))
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "audio scan") }
        var peak: Float = 0
        // Gated mean square over 400 ms blocks (a lightweight stand-in for BS.1770 loudness).
        var blockSum: Double = 0
        var blockCount = 0
        let blockSize = 48_000 * 2 * 4 / 10
        var gatedSum: Double = 0
        var gatedBlocks = 0
        while let s = out.copyNextSampleBuffer() {
            try control.checkpoint()
            guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                              dataPointerOut: &ptr) == kCMBlockBufferNoErr, let ptr else { continue }
            let count = length / 4
            ptr.withMemoryRebound(to: Float.self, capacity: count) { f in
                var m: Float = 0
                vDSP_maxmgv(f, 1, &m, vDSP_Length(count))
                peak = max(peak, m)
                var ss: Float = 0
                vDSP_svesq(f, 1, &ss, vDSP_Length(count))
                blockSum += Double(ss)
                blockCount += count
                if blockCount >= blockSize {
                    let ms = blockSum / Double(blockCount)
                    if ms > 1e-7 { // −70 dBFS absolute gate
                        gatedSum += ms
                        gatedBlocks += 1
                    }
                    blockSum = 0
                    blockCount = 0
                }
            }
        }
        guard peak > 0 else { return 1 }
        switch mode {
        case .none:
            return 1
        case .peak:
            return min(16, 0.891 / peak) // −1 dBFS
        case .loudness:
            guard gatedBlocks > 0 else { return 1 }
            let loudness = 10 * log10(gatedSum / Double(gatedBlocks)) - 0.691 + 3.0 // stereo sum approx.
            let gainDB = -16.0 - loudness
            let linear = Float(pow(10, gainDB / 20))
            return min(linear, 0.891 / peak) // never clip
        }
    }
}
