import AVFoundation
import Testing
@testable import Transcode

/// The picture an audio file gets when it has no cover art.
struct WaveformTests {
    /// Two seconds of mono audio: a tone at `amplitude`, silent in the second half.
    private func file(amplitude: Float) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("waveform-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88200))
        buffer.frameLength = 88200
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<88200 { samples[i] = i < 44100 ? amplitude * sin(Float(i) * 0.06) : 0 }
        let out = try AVAudioFile(forWriting: url, settings: format.settings)
        try out.write(from: buffer)
        return url
    }

    /// Height in pixels of the bright bar in a column of the picture.
    private func barHeight(_ image: CGImage, bar: Int) throws -> Int {
        let data = try #require(image.dataProvider?.data as Data?)
        let x = Int((Double(bar) + 0.5) * Double(image.width) / 36)
        return (0..<image.height).count { data[$0 * image.bytesPerRow + x * 4 + 2] > 160 }
    }

    @Test func loudPartsStandTallerThanSilence() throws {
        let url = try file(amplitude: 0.8)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(ThumbnailService.waveform(url))
        #expect(try barHeight(image, bar: 5) > 150)
        #expect(try barHeight(image, bar: 30) < 20)
    }

    @Test func silenceAndOtherFilesHaveNoWaveform() throws {
        let silent = try file(amplitude: 0)
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("waveform-\(UUID().uuidString).m4a")
        try Data("not audio".utf8).write(to: text)
        defer { for url in [silent, text] { try? FileManager.default.removeItem(at: url) } }
        #expect(ThumbnailService.waveform(silent) == nil)
        #expect(ThumbnailService.waveform(text) == nil)
    }
}
