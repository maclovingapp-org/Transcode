import Accelerate
import AudioToolbox
import Foundation

/// Voice isolation (removes background noise / music, keeps speech) with Apple's `AUSoundIsolation`
/// audio unit (`kAudioUnitSubType_AUSoundIsolation`, 'vois').
///
/// Implementation: the v2 audio unit is driven directly with `AudioUnitRender` and an input render
/// callback — no `AVAudioEngine`, so no audio device / HAL is touched and nothing can trigger a
/// microphone (TCC) prompt. The component is flagged sandbox-safe and runs in-process; its model ships
/// with macOS (no download, no network).
///
/// - Sample rates: the unit accepts any rate (it resamples internally; 44.1 kHz reports a fractional
///   latency of 2488.2 frames), so no external resampling is done.
/// - Channels: each channel is isolated independently in one unit instance (verified: a noise-only
///   channel next to a speech channel comes out silent). For 5.1/7.1 that keeps dialogue (mostly C)
///   and strips music/effects from all channels, which is what "isolate voice" means; cost scales
///   with channel count (≈100× realtime mono, ≈45× stereo, ≈14× 5.1 at 48 kHz on M5 Pro).
/// - Latency (≈2705 frames mono / 3665 stereo+ at 48 kHz, 4440 for `.highQualityVoice`) is removed:
///   output is shifted back and `flush()` pads the tail, so total output frames == total input frames
///   and output sample n lines up with input sample n.
///
/// Not thread-safe: use one instance from one thread (or serial queue) at a time.
public final class VoiceIsolator: @unchecked Sendable {
    public enum Model: Sendable, Hashable {
        /// `kAUSoundIsolationSoundType_Voice` — the unit's default.
        case voice
        /// `kAUSoundIsolationSoundType_HighQualityVoice` (macOS 15+), more latency.
        case highQualityVoice
    }

    public static var isAvailable: Bool { component != nil }

    public let sampleRate: Double
    public let channels: Int
    public let model: Model
    /// Processing delay of the unit that this class compensates, in frames.
    public let latencyFrames: Int

    /// Wet/dry: 1 = isolated voice only (default), 0 = original signal (still latency-aligned).
    public var mix: Double {
        didSet {
            mix = min(1, max(0, mix))
            applyMix()
        }
    }

    private let unit: AudioUnit
    private let input: VoiceIsolatorInput
    private let maxFrames: Int
    private let outputBuffers: [UnsafeMutablePointer<Float>]
    private let bufferList: UnsafeMutableAudioBufferListPointer
    private var sampleTime: Float64 = 0
    private var framesIn = 0
    private var framesOut = 0
    private var toDiscard: Int
    private var pendingBytes = Data()

    private static var component: AudioComponent? {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        return AudioComponentFindNext(nil, &desc)
    }

    public init(sampleRate: Double, channels: Int, model: Model = .voice, mix: Double = 1) throws {
        guard let component = Self.component else { throw EnhanceError.unsupported("AUSoundIsolation") }
        guard sampleRate >= 8000, sampleRate <= 384_000 else { throw EnhanceError.invalidInput("sample rate \(sampleRate)") }
        guard channels >= 1, channels <= 32 else { throw EnhanceError.invalidInput("\(channels) channels") }
        self.sampleRate = sampleRate
        self.channels = channels
        self.model = model
        self.mix = min(1, max(0, mix))

        var au: AudioUnit?
        let status = AudioComponentInstanceNew(component, &au)
        guard status == noErr, let au else { throw EnhanceError.unsupported("AUSoundIsolation instance (\(status))") }
        unit = au

        func check(_ s: OSStatus, _ what: String) throws {
            guard s == noErr else {
                AudioComponentInstanceDispose(au)
                throw EnhanceError.unsupported("AUSoundIsolation \(what) (\(s))")
            }
        }
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, asbdSize),
                  "input format \(sampleRate) Hz × \(channels)")
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, asbdSize),
                  "output format \(sampleRate) Hz × \(channels)")
        var slice: UInt32 = 4096
        _ = AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &slice, 4)

        let soundType: Float = model == .highQualityVoice
            ? Float(kAUSoundIsolationSoundType_HighQualityVoice) : Float(kAUSoundIsolationSoundType_Voice)
        try check(AudioUnitSetParameter(au, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0, soundType, 0),
                  "sound type")

        let input = VoiceIsolatorInput(channels: channels, capacity: 4096)
        self.input = input
        var callback = AURenderCallbackStruct(inputProc: voiceIsolatorRenderInput,
                                              inputProcRefCon: Unmanaged.passUnretained(input).toOpaque())
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                                       UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "render callback")
        try check(AudioUnitInitialize(au), "initialize")

        var maxSlice: UInt32 = 0
        var size = UInt32(4)
        AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxSlice, &size)
        maxFrames = max(64, min(4096, Int(maxSlice == 0 ? 1156 : maxSlice)))
        var latency: Float64 = 0
        size = UInt32(MemoryLayout<Float64>.size)
        AudioUnitGetProperty(au, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &size)
        latencyFrames = max(0, Int((latency * sampleRate).rounded()))
        toDiscard = latencyFrames

        outputBuffers = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
            p.initialize(repeating: 0, count: 4096)
            return p
        }
        bufferList = AudioBufferList.allocate(maximumBuffers: channels)
        applyMix()
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        for p in outputBuffers { p.deallocate() }
        free(bufferList.unsafeMutablePointer)
    }

    /// Processes interleaved Float32 samples (any length; partial frames are kept for the next call).
    /// Returns the isolated audio available so far — less than the input at first (latency), the rest
    /// comes from later calls and `flush()`.
    public func process(_ interleavedFloat32: Data) throws -> Data {
        let bytesPerFrame = 4 * channels
        var bytes = interleavedFloat32
        if !pendingBytes.isEmpty {
            bytes = pendingBytes + interleavedFloat32
            pendingBytes.removeAll(keepingCapacity: true)
        }
        let frames = bytes.count / bytesPerFrame
        if bytes.count % bytesPerFrame != 0 { pendingBytes = bytes.suffix(from: bytes.startIndex + frames * bytesPerFrame) }
        guard frames > 0 else { return Data() }
        var out = Data(capacity: frames * bytesPerFrame)
        try bytes.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Float.self)
            var done = 0
            while done < frames {
                let n = min(maxFrames, frames - done)
                stage(samples.baseAddress! + done * channels, frames: n)
                framesIn += n
                try render(frames: n, into: &out)
                done += n
            }
        }
        return out
    }

    /// Drains the unit's delay line so that total output == total input, then resets for a new stream.
    public func flush() throws -> Data {
        var out = Data()
        while framesOut < framesIn {
            let n = min(maxFrames, framesIn - framesOut + toDiscard)
            stage(nil, frames: n)
            try render(frames: n, into: &out)
        }
        reset()
        return out
    }

    /// Discards internal state (call between unrelated streams / after a seek).
    public func reset() {
        AudioUnitReset(unit, kAudioUnitScope_Global, 0)
        sampleTime = 0
        framesIn = 0
        framesOut = 0
        toDiscard = latencyFrames
        pendingBytes.removeAll()
    }

    // MARK: Private

    private func applyMix() {
        AudioUnitSetParameter(unit, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0, Float(mix * 100), 0)
    }

    /// De-interleaves `frames` frames into the callback's staging buffers (zeros when `src` is nil).
    private func stage(_ src: UnsafePointer<Float>?, frames: Int) {
        for c in 0..<channels {
            let dst = input.buffers[c]
            if let src {
                var zero: Float = 0 // strided de-interleave
                vDSP_vsadd(src + c, vDSP_Stride(channels), &zero, dst, 1, vDSP_Length(frames))
            } else {
                dst.update(repeating: 0, count: frames)
            }
        }
        input.available = frames
        input.offset = 0
    }

    private func render(frames n: Int, into out: inout Data) throws {
        for c in 0..<channels {
            bufferList[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4),
                                        mData: UnsafeMutableRawPointer(outputBuffers[c]))
        }
        var flags = AudioUnitRenderActionFlags()
        var ts = AudioTimeStamp()
        ts.mFlags = .sampleTimeValid
        ts.mSampleTime = sampleTime
        let status = AudioUnitRender(unit, &flags, &ts, 0, UInt32(n), bufferList.unsafeMutablePointer)
        guard status == noErr else { throw EnhanceError.processingFailed("AUSoundIsolation render (\(status))") }
        sampleTime += Float64(n)

        let skip = min(toDiscard, n)
        toDiscard -= skip
        let emit = min(n - skip, framesIn - framesOut)
        guard emit > 0 else { return }
        // The unit may hand back its own buffers; read through the list, not our pointers.
        let srcs: [UnsafePointer<Float>] = (0..<channels).map { c in
            UnsafePointer(bufferList[c].mData!.assumingMemoryBound(to: Float.self))
        }
        let start = out.count
        out.count += emit * channels * 4
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Float.self).baseAddress! + start / 4
            var zero: Float = 0
            for c in 0..<channels { // strided interleave
                vDSP_vsadd(srcs[c] + skip, 1, &zero, dst + c, vDSP_Stride(channels), vDSP_Length(emit))
            }
        }
        framesOut += emit
    }
}

/// Staging area the input render callback reads from.
final class VoiceIsolatorInput: @unchecked Sendable {
    let buffers: [UnsafeMutablePointer<Float>]
    var available = 0
    var offset = 0

    init(channels: Int, capacity: Int) {
        buffers = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
            p.initialize(repeating: 0, count: capacity)
            return p
        }
    }

    deinit { for p in buffers { p.deallocate() } }
}

private func voiceIsolatorRenderInput(
    _ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ timeStamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frameCount: UInt32,
    _ ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let input = Unmanaged<VoiceIsolatorInput>.fromOpaque(refCon).takeUnretainedValue()
    guard let ioData else { return noErr }
    let list = UnsafeMutableAudioBufferListPointer(ioData)
    let n = Int(frameCount)
    let have = max(0, min(n, input.available - input.offset))
    for (c, buffer) in list.enumerated() {
        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        if c < input.buffers.count, have > 0 {
            data.update(from: input.buffers[c] + input.offset, count: have)
        }
        if have < n { (data + have).update(repeating: 0, count: n - have) }
    }
    input.offset += have
    return noErr
}
