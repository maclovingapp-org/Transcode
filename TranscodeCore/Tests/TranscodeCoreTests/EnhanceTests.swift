import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import TranscodeCore

// MARK: - Pixel helpers

enum EnhanceTestPixels {
    static func make(_ format: OSType, _ w: Int, _ h: Int) -> CVPixelBuffer {
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, format, attrs as CFDictionary, &pb)
        return pb!
    }

    /// 420v buffer with luma from `luma` (0…255, clamped to video range) and neutral chroma.
    static func yuv(_ w: Int, _ h: Int, luma: [UInt8]) -> CVPixelBuffer {
        let pb = make(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, w, h)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVPixelBufferLockBaseAddress(pb, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let ybpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        luma.withUnsafeBufferPointer { src in
            for r in 0..<h { (y + r * ybpr).update(from: src.baseAddress! + r * w, count: w) }
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvbpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for r in 0..<(h / 2) { (uv + r * uvbpr).update(repeating: 128, count: w) }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// Luma plane of an 8-bit bi-planar buffer (converts other formats to 420v first).
    static func luma(_ pb: CVPixelBuffer) throws -> [UInt8] {
        var src = pb
        if CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            src = make(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
            try EnhanceConverter().transfer(pb, to: src)
        }
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        CVPixelBufferLockBaseAddress(src, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(src, 0)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
        var out = [UInt8](repeating: 0, count: w * h)
        out.withUnsafeMutableBufferPointer { dst in
            for r in 0..<h { (dst.baseAddress! + r * w).update(from: y + r * bpr, count: w) }
        }
        return out
    }

    static func psnr(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int, border: Int = 8) -> Double {
        var se = 0.0, n = 0
        for y in border..<(height - border) {
            for x in border..<(width - border) {
                let d = Double(a[y * width + x]) - Double(b[y * width + x])
                se += d * d
                n += 1
            }
        }
        return 10 * log10(255 * 255 / max(se / Double(n), 1e-9))
    }

    /// Sharp-edged synthetic pattern (stripes, rings, blocks, diagonals) — the kind of content SR should beat bilinear on.
    static func pattern(_ w: Int, _ h: Int) -> [UInt8] {
        var p = [UInt8](repeating: 40, count: w * h)
        let cx = Double(w) * 0.5, cy = Double(h) * 0.5, unit = Double(w) / 1920
        var rng: UInt64 = 42
        var blocks: [(Int, Int, Int, Int, UInt8)] = []
        for _ in 0..<160 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let bx = Int(rng >> 33) % (w / 3) + 2 * w / 3, by = Int(rng >> 13) % h
            let bw = Int(Double(4 + Int(rng >> 50) % 40) * unit), bh = Int(Double(4 + Int(rng >> 40) % 24) * unit)
            blocks.append((bx, by, bw, bh, UInt8(60 + Int(rng >> 56) % 180)))
        }
        for y in 0..<h {
            for x in 0..<w {
                var v: Double = 40
                if x < w / 3 {
                    let period = Double(8 + (y * 24 / h)) * unit
                    v = Int(Double(x) / period) % 2 == 0 ? 30 : 220
                } else if x < 2 * w / 3 {
                    let r = ((Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)).squareRoot()
                    v = Int(r / (10 * unit)) % 2 == 0 ? 200 : 50
                    if (x + y) % Int(40 * unit) < Int(3 * unit) { v = 235 }
                }
                p[y * w + x] = UInt8(max(16, min(235, v)))
            }
        }
        for (bx, by, bw, bh, c) in blocks {
            for y in by..<min(h, by + bh) { for x in bx..<min(w, bx + bw) { p[y * w + x] = c } }
        }
        return p
    }

    static func boxDown2(_ src: [UInt8], _ w: Int, _ h: Int) -> [UInt8] {
        let ow = w / 2, oh = h / 2
        var out = [UInt8](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            for x in 0..<ow {
                let s = Int(src[2 * y * w + 2 * x]) + Int(src[2 * y * w + 2 * x + 1])
                    + Int(src[(2 * y + 1) * w + 2 * x]) + Int(src[(2 * y + 1) * w + 2 * x + 1])
                out[y * ow + x] = UInt8((s + 2) / 4)
            }
        }
        return out
    }

    static func bilinearUp2(_ src: [UInt8], _ w: Int, _ h: Int) -> [UInt8] {
        let ow = w * 2, oh = h * 2
        var out = [UInt8](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let fy = max(0, min(Double(h - 1), (Double(y) + 0.5) / 2 - 0.5))
            let y0 = Int(fy), y1 = min(h - 1, y0 + 1), ty = fy - Double(y0)
            for x in 0..<ow {
                let fx = max(0, min(Double(w - 1), (Double(x) + 0.5) / 2 - 0.5))
                let x0 = Int(fx), x1 = min(w - 1, x0 + 1), tx = fx - Double(x0)
                let a = Double(src[y0 * w + x0]) * (1 - tx) + Double(src[y0 * w + x1]) * tx
                let b = Double(src[y1 * w + x0]) * (1 - tx) + Double(src[y1 * w + x1]) * tx
                out[y * ow + x] = UInt8((a * (1 - ty) + b * ty).rounded())
            }
        }
        return out
    }

    static func time(_ i: Int, _ fps: Int32 = 30) -> CMTime { CMTime(value: CMTimeValue(i), timescale: fps) }
}

// MARK: - Audio helpers

enum EnhanceTestAudio {
    /// Speech-band synthetic "voice": harmonics of a gliding 130 Hz f0 shaped by formants, three
    /// syllables per second followed by a 0.4 s pause. Returns the clean signal and the gap ranges.
    static func voice(sampleRate sr: Double, seconds: Double) -> (signal: [Float], gaps: [Range<Int>]) {
        let n = Int(sr * seconds)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let cyc = t.truncatingRemainder(dividingBy: 1)
            var env = 0.0
            if cyc < 0.6 { env = pow(sin(.pi * (cyc / 0.2).truncatingRemainder(dividingBy: 1)), 2) }
            let f0 = 130 + 25 * sin(2 * .pi * 3 * t) + 10 * sin(2 * .pi * 0.7 * t)
            phase += 2 * .pi * f0 / sr
            guard env > 0 else { continue }
            var v = 0.0
            var h = 1
            while Double(h) * f0 < 5000 {
                let fh = f0 * Double(h)
                let w = exp(-pow((fh - 700) / 250, 2)) + 0.6 * exp(-pow((fh - 1200) / 300, 2))
                    + 0.3 * exp(-pow((fh - 2600) / 400, 2)) + 0.05
                v += w * sin(Double(h) * phase) / Double(h).squareRoot()
                h += 1
            }
            out[i] = Float(0.15 * env * v)
        }
        var gaps: [Range<Int>] = []
        var s = 0
        while s + Int(0.95 * sr) <= n {
            gaps.append((s + Int(0.65 * sr))..<(s + Int(0.95 * sr)))
            s += Int(sr)
        }
        return (out, gaps)
    }

    static func whiteNoise(count: Int, amplitude: Float, seed: UInt64) -> [Float] {
        var rng = seed
        return (0..<count).map { _ in
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return (Float(rng >> 40) / Float(1 << 24) - 0.5) * 2 * amplitude
        }
    }

    static func interleave(_ chans: [[Float]]) -> Data {
        let n = chans[0].count, c = chans.count
        var out = [Float](repeating: 0, count: n * c)
        for i in 0..<n { for k in 0..<c { out[i * c + k] = chans[k][i] } }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func deinterleave(_ data: Data, channels: Int) -> [[Float]] {
        let f = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let n = f.count / channels
        return (0..<channels).map { c in (0..<n).map { f[$0 * channels + c] } }
    }

    /// Feeds `data` in pseudo-random chunk sizes (not frame-aligned) and flushes.
    static func run(_ iso: VoiceIsolator, _ data: Data, seed: UInt64 = 3) throws -> Data {
        var out = Data()
        var rng = seed
        var pos = 0
        while pos < data.count {
            rng = rng &* 6364136223846793005 &+ 1
            let len = min(data.count - pos, 1 + Int(rng >> 52) % 9000)
            out += try iso.process(data.subdata(in: pos..<(pos + len)))
            pos += len
        }
        out += try iso.flush()
        return out
    }

    static func energy(_ x: [Float], _ r: Range<Int>) -> Double {
        var s = 0.0
        for i in r { s += Double(x[i]) * Double(x[i]) }
        return s
    }

    /// Lag (in samples, −maxLag…maxLag) of `y` relative to `x`. Coarse: cross-correlate 1 ms energy
    /// envelopes (syllable rhythm, unambiguous); fine: waveform cross-correlation within ±2 ms of that.
    static func bestLag(_ x: [Float], _ y: [Float], maxLag: Int, sampleRate: Double = 48_000) -> Int {
        let n = min(x.count, y.count)
        let block = max(1, Int(sampleRate / 1000))
        func envelope(_ s: [Float]) -> [Double] {
            stride(from: 0, to: n - block, by: block).map { b in
                var e = 0.0
                for i in b..<(b + block) { e += Double(s[i]) * Double(s[i]) }
                return e.squareRoot()
            }
        }
        let ex = envelope(x), ey = envelope(y)
        let maxB = maxLag / block + 1
        var coarse = 0, bestV = -Double.infinity
        for lb in -maxB...maxB {
            var s = 0.0
            for k in maxB..<(ex.count - maxB) { s += ex[k] * ey[k + lb] }
            if s > bestV { bestV = s; coarse = lb * block }
        }
        var best = coarse
        bestV = -Double.infinity
        let margin = maxLag + 3 * block
        for lag in (coarse - 2 * block)...(coarse + 2 * block) {
            var s = 0.0
            var i = margin
            while i < n - margin { s += Double(x[i]) * Double(y[i + lag]); i += 2 }
            if s > bestV { bestV = s; best = lag }
        }
        return best
    }
}

// MARK: - Tests

@Suite("AI enhancement building blocks", .serialized)
struct EnhanceTests {
    typealias P = EnhanceTestPixels

    @Test("Super resolution 2×: double size and beats bilinear on a downscaled pattern",
          .enabled(if: SuperResolutionUpscaler.isSupported(scale: 2)))
    func upscale2x() throws {
        #expect(SuperResolutionUpscaler.supportedScales.contains(2))
        #expect(SuperResolutionUpscaler.modelStatus(engine: .lowLatency, scale: 2) == .ready)
        for (hw, hh) in [(1920, 1080), (3840, 2160)] {
            let hi = P.pattern(hw, hh)
            let lw = hw / 2, lh = hh / 2
            let lo = P.boxDown2(hi, hw, hh)
            let up = try SuperResolutionUpscaler(width: lw, height: lh, scale: 2)
            let src = P.yuv(lw, lh, luma: lo)
            let out = try up.upscale(src, presentationTime: P.time(0))
            #expect(CVPixelBufferGetWidth(out) == hw && CVPixelBufferGetHeight(out) == hh)
            #expect(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            #expect(EnhanceAttachments.string(out, kCVImageBufferYCbCrMatrixKey) == kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            let sr = P.psnr(try P.luma(out), hi, width: hw, height: hh)
            let bl = P.psnr(P.bilinearUp2(lo, lw, lh), hi, width: hw, height: hh)
            print("[enhance] SR 2× \(lw)×\(lh)→\(hw)×\(hh) tiles=\(up.tilesPerFrame): PSNR SR \(String(format: "%.2f", sr)) dB vs bilinear \(String(format: "%.2f", bl)) dB")
            #expect(sr > bl + 0.5)
            if let layout = TileLayout.make(width: lw, height: lh, scale: 2), !layout.isSingleTile {
                // Stitch seams: error in a ±4 px band around internal cuts shouldn't stand out.
                // Compared with bilinear in the same band, since cuts may land on busy content.
                let srLuma = try P.luma(out), blLuma = P.bilinearUp2(lo, lw, lh)
                func meanAbs(_ cols: Set<Int>?, _ rows: Set<Int>?, _ o: [UInt8]) -> Double {
                    var s = 0.0, n = 0
                    for y in 8..<(hh - 8) { for x in 8..<(hw - 8) {
                        let inBand = (cols?.contains(x) ?? false) || (rows?.contains(y) ?? false)
                        if cols == nil && rows == nil || inBand {
                            s += abs(Double(o[y * hw + x]) - Double(hi[y * hw + x])); n += 1
                        }
                    } }
                    return s / Double(max(n, 1))
                }
                let cols = Set(layout.cutsX.dropFirst().dropLast().flatMap { c in (2 * c - 4)..<(2 * c + 4) })
                let rows = Set(layout.cutsY.dropFirst().dropLast().flatMap { c in (2 * c - 4)..<(2 * c + 4) })
                let srRatio = meanAbs(cols, rows, srLuma) / meanAbs(nil, nil, srLuma)
                let blRatio = meanAbs(cols, rows, blLuma) / meanAbs(nil, nil, blLuma)
                print("[enhance] SR tiled seams: band/overall error ratio \(String(format: "%.2f", srRatio)) (bilinear \(String(format: "%.2f", blRatio)))")
                #expect(srRatio < blRatio * 1.25)
            }

            // Throughput.
            let n = 30
            let clock = ContinuousClock()
            let t = try clock.measure { for i in 0..<n { _ = try up.upscale(src, presentationTime: P.time(i)) } }
            let fps = Double(n) / (Double(t.components.attoseconds) / 1e18 + Double(t.components.seconds))
            print("[enhance] SR 2× \(lw)×\(lh)→\(hw)×\(hh): \(String(format: "%.1f", fps)) fps")
        }
    }

    @Test("Super resolution keeps BGRA and x420 formats", .enabled(if: SuperResolutionUpscaler.isSupported(scale: 2)))
    func upscaleFormats() throws {
        let lo = P.boxDown2(P.pattern(1280, 720), 1280, 720)
        let yuv = P.yuv(640, 360, luma: lo)
        let conv = try EnhanceConverter()
        let up = try SuperResolutionUpscaler(width: 640, height: 360, scale: 2)
        for f in [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] {
            let src = P.make(f, 640, 360)
            try conv.transfer(yuv, to: src)
            let out = try up.upscale(src, presentationTime: P.time(0))
            #expect(CVPixelBufferGetPixelFormatType(out) == f)
            #expect(CVPixelBufferGetWidth(out) == 1280 && CVPixelBufferGetHeight(out) == 720)
        }
    }

    @Test("Super resolution 4× (full-quality engine, if its model is installed)",
          .enabled(if: SuperResolutionUpscaler.modelStatus(engine: .fullQuality, width: 480, height: 270, scale: 4) == .ready))
    func upscale4xFullQuality() throws {
        let hi = P.pattern(1920, 1080)
        let lo = P.boxDown2(P.boxDown2(hi, 1920, 1080), 960, 540)
        let src = P.yuv(480, 270, luma: lo)
        let full: SuperResolutionUpscaler
        do {
            full = try SuperResolutionUpscaler(width: 480, height: 270, scale: 4, engine: .fullQuality)
        } catch let error as EnhanceError {
            // The OS said the model was ready but couldn't load it (a system problem, such as a stale
            // compiled-model cache). Record it without failing the suite; anything else still fails.
            guard case .modelNotReady = error else { throw error }
            withKnownIssue("The OS couldn't load the full-quality super resolution model") { throw error }
            return
        }
        let fast = try SuperResolutionUpscaler(width: 480, height: 270, scale: 4, engine: .lowLatency)
        let a = try full.upscale(src, presentationTime: P.time(0))
        let b = try fast.upscale(src, presentationTime: P.time(0))
        #expect(CVPixelBufferGetWidth(a) == 1920 && CVPixelBufferGetHeight(a) == 1080)
        #expect(CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let pa = P.psnr(try P.luma(a), hi, width: 1920, height: 1080)
        let pb = P.psnr(try P.luma(b), hi, width: 1920, height: 1080)
        let bl = P.psnr(P.bilinearUp2(P.bilinearUp2(lo, 480, 270), 960, 540), hi, width: 1920, height: 1080)
        print("[enhance] SR 4× 480×270→1920×1080: full-quality \(String(format: "%.2f", pa)) dB, low-latency \(String(format: "%.2f", pb)) dB, bilinear \(String(format: "%.2f", bl)) dB")
        #expect(pa > bl - 1) // PSNR barely separates them on this aliased pattern; mostly a smoke test
    }

    @Test("Frame interpolation puts a moving square halfway at phase 0.5", .enabled(if: FrameInterpolator.isSupported))
    func interpolateSquare() throws {
        let w = 1920, h = 1080, side = 64, top = 500
        func frame(_ x0: Int) -> CVPixelBuffer {
            var l = [UInt8](repeating: 16, count: w * h)
            for y in top..<(top + side) { for x in x0..<(x0 + side) { l[y * w + x] = 235 } }
            return P.yuv(w, h, luma: l)
        }
        let a = frame(100), b = frame(200)
        let fi = try FrameInterpolator(width: w, height: h)
        let outs = try fi.interpolate(from: a, to: b, phases: [0.25, 0.5, 0.75], times: (P.time(0), P.time(1)))
        #expect(outs.count == 3)
        for (phase, out) in zip([0.25, 0.5, 0.75], outs) {
            #expect(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let l = try P.luma(out)
            var sx = 0.0, sy = 0.0, m = 0.0
            for y in 0..<h { for x in 0..<w where l[y * w + x] > 128 { sx += Double(x); sy += Double(y); m += 1 } }
            let cx = sx / max(m, 1) - Double(side) / 2 + 0.5, cy = sy / max(m, 1) - Double(side) / 2 + 0.5
            let expected = 100 + 100 * phase
            print("[enhance] FRC phase \(phase): square left edge ≈ \(String(format: "%.1f", cx)) (expected \(expected)), top ≈ \(String(format: "%.1f", cy)), area \(Int(m))")
            #expect(abs(cx - expected) < 8)
            #expect(abs(cy - Double(top)) < 4)
            #expect(m > Double(side * side) * 0.6 && m < Double(side * side) * 1.4)
        }

        // Throughput: sequential pairs, one mid frame each.
        let frames = (0..<8).map { frame(100 + $0 * 12) }
        let n = 24
        let clock = ContinuousClock()
        let t = try clock.measure {
            for i in 0..<n {
                _ = try fi.interpolate(from: frames[i % 8], to: frames[(i + 1) % 8], phases: [0.5],
                                       times: (P.time(i), P.time(i + 1)))
            }
        }
        let secs = Double(t.components.seconds) + Double(t.components.attoseconds) / 1e18
        print("[enhance] FRC 1920×1080 420v, 1 phase/pair: \(String(format: "%.1f", Double(n) / secs)) interpolated fps")
        #expect(throws: EnhanceError.self) { try fi.interpolate(from: a, to: b, phases: [1.2], times: (P.time(0), P.time(1))) }
    }

    @Test("Temporal denoise lowers noise variance on a static noisy sequence", .enabled(if: TemporalDenoiser.isSupported))
    func denoise() throws {
        let w = 1280, h = 720
        var clean = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            var v = 60.0 + 120.0 * Double(x) / Double(w)
            if (x / 80 + y / 80) % 2 == 0 { v += 30 }
            clean[y * w + x] = UInt8(v)
        } }
        var rng: UInt64 = 9
        func gauss() -> Double {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let u1 = max(1e-9, Double(rng >> 11) / Double(1 << 53))
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let u2 = Double(rng >> 11) / Double(1 << 53)
            return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
        }
        let count = 12
        var inputVar = 0.0
        let frames: [CVPixelBuffer] = (0..<count).map { _ in
            var l = clean
            var se = 0.0
            for i in 0..<l.count {
                let v = Double(clean[i]) + 8 * gauss()
                l[i] = UInt8(max(16, min(235, v.rounded())))
                let d = Double(l[i]) - Double(clean[i]); se += d * d
            }
            inputVar += se / Double(l.count)
            return P.yuv(w, h, luma: l)
        }
        inputVar /= Double(count)

        let dn = try TemporalDenoiser(width: w, height: h, strength: 1)
        var outs: [(CVPixelBuffer, CMTime)] = []
        let clock = ContinuousClock()
        let t = try clock.measure {
            for (i, f) in frames.enumerated() {
                let got = try dn.push(f, presentationTime: P.time(i))
                if i < dn.lookAhead { #expect(got.isEmpty) }
                outs += got
            }
            outs += try dn.flush()
        }
        #expect(outs.count == count)
        #expect(outs.map(\.1) == (0..<count).map { P.time($0) })
        var outVar = 0.0
        for (pb, _) in outs[1..<(count - 1)] {
            #expect(CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let l = try P.luma(pb)
            var se = 0.0
            for i in 0..<l.count { let d = Double(l[i]) - Double(clean[i]); se += d * d }
            outVar += se / Double(l.count)
        }
        outVar /= Double(count - 2)
        let secs = Double(t.components.seconds) + Double(t.components.attoseconds) / 1e18
        print("[enhance] TNF \(w)×\(h): noise variance \(String(format: "%.1f", inputVar)) → \(String(format: "%.1f", outVar)); \(String(format: "%.1f", Double(count) / secs)) fps incl. conversion")
        #expect(outVar < inputVar * 0.6)

        // 10-bit and 1080p throughput.
        let big = try TemporalDenoiser(width: 1920, height: 1080, strength: 0.5)
        let src = P.make(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 1920, 1080)
        try EnhanceConverter().transfer(P.yuv(1920, 1080, luma: P.pattern(1920, 1080)), to: src)
        var n = 0
        let t2 = try clock.measure {
            for i in 0..<30 { n += try big.push(src, presentationTime: P.time(i)).count }
            for (pb, _) in try big.flush() {
                n += 1
                #expect(CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            }
        }
        #expect(n == 30)
        let s2 = Double(t2.components.seconds) + Double(t2.components.attoseconds) / 1e18
        print("[enhance] TNF 1920×1080 x420: \(String(format: "%.1f", 30 / s2)) fps incl. conversion")
    }

    @Test("Voice isolation: length preserved, aligned, noise in gaps removed", .enabled(if: VoiceIsolator.isAvailable))
    func voiceIsolation() throws {
        let sr = 48_000.0
        let (clean, gaps) = EnhanceTestAudio.voice(sampleRate: sr, seconds: 8)
        let noise = EnhanceTestAudio.whiteNoise(count: clean.count, amplitude: 0.05, seed: 11)
        let noisy = zip(clean, noise).map { $0 + $1 }
        let iso = try VoiceIsolator(sampleRate: sr, channels: 1)
        #expect(iso.latencyFrames > 0)
        let clock = ContinuousClock()
        var outData = Data()
        let t = try clock.measure { outData = try EnhanceTestAudio.run(iso, EnhanceTestAudio.interleave([noisy])) }
        let out = EnhanceTestAudio.deinterleave(outData, channels: 1)[0]
        #expect(out.count == noisy.count)

        let lag = EnhanceTestAudio.bestLag(clean, out, maxLag: 4000)
        var nIn = 0.0, nOut = 0.0
        for g in gaps { nIn += EnhanceTestAudio.energy(noisy, g); nOut += EnhanceTestAudio.energy(out, g) }
        let reduction = 10 * log10(nIn / max(nOut, 1e-12))
        let secs = Double(t.components.seconds) + Double(t.components.attoseconds) / 1e18
        print("[enhance] Voice isolation mono 48 kHz: latency \(iso.latencyFrames) frames compensated, residual lag \(lag), gap noise −\(String(format: "%.1f", reduction)) dB, \(String(format: "%.0f", 8 / secs))× realtime")
        #expect(abs(lag) <= 2)
        #expect(reduction > 15)
    }

    @Test("Voice isolation dry mix is sample-exact; stereo and 44.1 kHz work", .enabled(if: VoiceIsolator.isAvailable))
    func voiceIsolationAlignment() throws {
        for (sr, ch) in [(48_000.0, 2), (44_100.0, 2), (44_100.0, 1)] {
            let (clean, gaps) = EnhanceTestAudio.voice(sampleRate: sr, seconds: 4)
            let chans = (0..<ch).map { c in
                zip(clean, EnhanceTestAudio.whiteNoise(count: clean.count, amplitude: 0.05, seed: UInt64(5 + c))).map { $0 + $1 }
            }
            let input = EnhanceTestAudio.interleave(chans)

            let dry = try VoiceIsolator(sampleRate: sr, channels: ch, mix: 0)
            let dryOut = try EnhanceTestAudio.run(dry, input)
            #expect(dryOut.count == input.count)
            let a = EnhanceTestAudio.deinterleave(dryOut, channels: ch)
            var maxDiff: Float = 0
            for c in 0..<ch { for i in 0..<clean.count { maxDiff = max(maxDiff, abs(a[c][i] - chans[c][i])) } }
            #expect(maxDiff < 1e-3, "dry path misaligned at \(sr) Hz × \(ch): max diff \(maxDiff)")

            let wet = try VoiceIsolator(sampleRate: sr, channels: ch)
            let clock = ContinuousClock()
            var wetOut = Data()
            let t = try clock.measure { wetOut = try EnhanceTestAudio.run(wet, input, seed: 99) }
            #expect(wetOut.count == input.count)
            let b = EnhanceTestAudio.deinterleave(wetOut, channels: ch)
            var nIn = 0.0, nOut = 0.0
            for g in gaps { nIn += EnhanceTestAudio.energy(chans[0], g); nOut += EnhanceTestAudio.energy(b[0], g) }
            let secs = Double(t.components.seconds) + Double(t.components.attoseconds) / 1e18
            let lag = EnhanceTestAudio.bestLag(clean, b[0], maxLag: 4000, sampleRate: sr)
            print("[enhance] Voice isolation \(Int(sr)) Hz × \(ch): dry max diff \(maxDiff), latency \(wet.latencyFrames), lag \(lag), gap noise −\(String(format: "%.1f", 10 * log10(nIn / max(nOut, 1e-12)))) dB, \(String(format: "%.0f", 4 / secs))× realtime")
            #expect(abs(lag) <= 2)
            #expect(nOut < nIn / 30)
        }
    }

    @Test("Tile layout covers the frame within processor limits")
    func tileLayout() throws {
        guard SuperResolutionUpscaler.isSupported(scale: 2) else { return }
        let l = try #require(TileLayout.make(width: 1920, height: 1080, scale: 2))
        #expect(l.cutsX.first == 0 && l.cutsX.last == 1920 && l.cutsY.first == 0 && l.cutsY.last == 1080)
        for (i, x) in l.xs.enumerated() {
            #expect(l.cutsX[i] >= x && l.cutsX[i + 1] <= x + l.tileWidth)
            #expect(x % 2 == 0 && l.cutsX[i] % 2 == 0)
        }
        for (i, y) in l.ys.enumerated() { #expect(l.cutsY[i] >= y && l.cutsY[i + 1] <= y + l.tileHeight) }
        let single = try #require(TileLayout.make(width: 960, height: 540, scale: 2))
        #expect(single.isSingleTile)
        print("[enhance] 1920×1080 @2× tiles: \(l.xs.count)×\(l.ys.count) of \(l.tileWidth)×\(l.tileHeight)")
    }
}
