import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Apple's temporal noise filter as a frame stage (holds two frames of look-ahead).
final class DenoiseStage: FrameStage {
    private let denoiser: TemporalDenoiser

    init(width: Int, height: Int, strength: Double) throws {
        denoiser = try TemporalDenoiser(width: width, height: height, strength: strength)
    }

    func push(_ buffer: CVPixelBuffer, at time: CMTime) throws -> [(CVPixelBuffer, CMTime)] {
        try denoiser.push(buffer, presentationTime: time)
    }

    func flush() throws -> [(CVPixelBuffer, CMTime)] { try denoiser.flush() }
}

/// Fills the gaps between frames with interpolated ones so the output runs at `targetFPS`
/// (smooth slow motion, frame-rate boost). Frames already close enough together pass through.
final class InterpolationStage: FrameStage {
    private let interpolator: FrameInterpolator
    private let step: Double
    private var previous: (CVPixelBuffer, CMTime)?

    init(width: Int, height: Int, targetFPS: Double) throws {
        interpolator = try FrameInterpolator(width: width, height: height)
        step = 1 / max(1, targetFPS)
    }

    func push(_ buffer: CVPixelBuffer, at time: CMTime) throws -> [(CVPixelBuffer, CMTime)] {
        defer { previous = (buffer, time) }
        guard let (a, ta) = previous else { return [] }
        var out = [(a, ta)]
        let gap = (time - ta).seconds
        // Only fill real gaps; a gap of many seconds is a scene change or a cut, not motion.
        guard gap > step * 1.25, gap < 1 else { return out }
        var phases: [Float] = []
        var t = step
        while t < gap - step * 0.25 {
            phases.append(Float(t / gap))
            t += step
        }
        guard !phases.isEmpty else { return out }
        let frames = try interpolator.interpolate(from: a, to: buffer, phases: phases, times: (ta, time))
        for (p, f) in zip(phases, frames) { out.append((f, FrameInterpolator.time(at: p, from: ta, to: time))) }
        return out
    }

    func flush() throws -> [(CVPixelBuffer, CMTime)] {
        defer { previous = nil }
        return previous.map { [$0] } ?? []
    }
}

/// Apple's super-resolution upscaler as a frame stage.
final class UpscaleStage: FrameStage {
    private let upscaler: SuperResolutionUpscaler

    init(width: Int, height: Int, scale: Int) throws {
        upscaler = try SuperResolutionUpscaler(width: width, height: height, scale: scale)
    }

    func push(_ buffer: CVPixelBuffer, at time: CMTime) throws -> [(CVPixelBuffer, CMTime)] {
        [(try upscaler.upscale(buffer, presentationTime: time), time)]
    }

    func flush() throws -> [(CVPixelBuffer, CMTime)] { [] }
}

/// Runs decoded audio through Apple's Sound Isolation. Output is re-timed contiguously from the first input
/// buffer; the isolator compensates its own latency, so the total length is unchanged.
final class VoiceIsolationTransform {
    private let isolator: VoiceIsolator
    private var format: CMAudioFormatDescription?
    private var next: CMTime?
    private var bytesPerFrame = 0
    private var finished = false

    init(sampleRate: Double, channels: Int) throws {
        isolator = try VoiceIsolator(sampleRate: sampleRate, channels: channels)
    }

    /// Feed the next decoded buffer (nil at end of stream); returns a processed buffer, or nil when there's
    /// nothing to emit yet (the caller keeps pulling).
    func process(_ sample: CMSampleBuffer?) throws -> CMSampleBuffer? {
        if let sample {
            guard let block = CMSampleBufferGetDataBuffer(sample), let fd = CMSampleBufferGetFormatDescription(sample),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { return sample }
            if format == nil {
                format = fd
                bytesPerFrame = Int(asbd.mBytesPerFrame)
                next = CMSampleBufferGetPresentationTimeStamp(sample)
            }
            let length = CMBlockBufferGetDataLength(block)
            var input = Data(count: length)
            _ = input.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            return try emit(isolator.process(input))
        }
        guard !finished else { return nil }
        finished = true
        return try emit(isolator.flush())
    }

    private func emit(_ pcm: Data) throws -> CMSampleBuffer? {
        guard !pcm.isEmpty, let format, let start = next, bytesPerFrame > 0 else { return nil }
        let frames = pcm.count / bytesPerFrame
        guard let block = Remuxer.block([pcm]) else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                   sampleCount: frames, presentationTimeStamp: start,
                                                                   packetDescriptions: nil, sampleBufferOut: &sample) == noErr
        else { return nil }
        let rate = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mSampleRate ?? 48000
        next = start + CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate.rounded()))
        return sample
    }
}
