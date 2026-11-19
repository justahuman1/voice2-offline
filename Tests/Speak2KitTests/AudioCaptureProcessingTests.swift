import AVFoundation
import Testing
@testable import Speak2Kit

struct AudioCaptureProcessingTests {
    @Test func usesSecondChannelWhenFirstIsSilent() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                channels: 2, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        let channels = try #require(buffer.floatChannelData)
        for index in 0..<64 {
            channels[0][index] = 0
            channels[1][index] = 0.25
        }
        let selected = try #require(AudioCaptureProcessing.preferredChannel(in: buffer, previousChannel: 0))
        #expect(selected.index == 1)
        #expect(selected.rms == 0.25)
    }

    @Test func keepsPreviousChannelAtNearlyEqualLevels() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
                                                channels: 2, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32))
        buffer.frameLength = 32
        let channels = try #require(buffer.floatChannelData)
        for index in 0..<32 {
            channels[0][index] = 0.4
            channels[1][index] = 0.5
        }
        let selected = try #require(AudioCaptureProcessing.preferredChannel(in: buffer, previousChannel: 0))
        #expect(selected.index == 0)
    }

    @Test(arguments: [16_000.0, 32_000.0, 44_100.0, 48_000.0, 96_000.0])
    func preservesDurationAcrossInputRates(rate: Double) throws {
        let samples = [Float](repeating: 0.25, count: Int(rate) * 2 + 137)
        let result = try AudioCaptureProcessing.resampleMono(samples, from: rate, to: 16_000)
        let expectedCount = Int((Double(samples.count) * 16_000 / rate).rounded())
        #expect(abs(result.count - expectedCount) <= 1)
        #expect(abs(result[result.count / 2] - 0.25) < 0.01)
    }
}
