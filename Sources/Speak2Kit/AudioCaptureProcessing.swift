import AVFoundation

/// PCM processing shared by the recorder and its hardware-independent tests.
public enum AudioCaptureProcessing {
    /// Preserve speech on inputs where the microphone is connected to a channel
    /// other than the first. Prefer the previous channel when levels are similar.
    public static func preferredChannel(in buffer: AVAudioPCMBuffer, previousChannel: Int) -> (index: Int, rms: Float)? {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return nil }

        let current = min(max(previousChannel, 0), channels - 1)
        var strongest = current
        var strongestEnergy: Float = 0
        var currentEnergy: Float = 0
        for channel in 0..<channels {
            var energy: Float = 0
            for index in 0..<frames {
                let sample = data[channel][index]
                if sample.isFinite { energy += sample * sample }
            }
            if channel == current { currentEnergy = energy }
            if energy > strongestEnergy {
                strongest = channel
                strongestEnergy = energy
            }
        }

        // A 6 dB margin avoids changing channels for small level fluctuations.
        if strongestEnergy <= currentEnergy * 4 {
            return (current, sqrt(currentEnergy / Float(frames)))
        }
        return (strongest, sqrt(strongestEnergy / Float(frames)))
    }

    public static func resampleMono(_ samples: [Float], from inputRate: Double, to outputRate: Double) throws -> [Float] {
        guard inputRate.isFinite, outputRate.isFinite, inputRate > 0, outputRate > 0 else {
            throw ConversionError.invalidFormat
        }
        if samples.isEmpty || inputRate == outputRate { return samples }

        let chunkSize: AVAudioFrameCount = 4_096
        guard
            let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
            let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: source, to: target),
            let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunkSize),
            let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunkSize),
            let inputChannel = input.floatChannelData?[0],
            let outputChannel = output.floatChannelData?[0]
        else {
            throw ConversionError.invalidFormat
        }

        var offset = 0
        var result: [Float] = []
        result.reserveCapacity(Int((Double(samples.count) * outputRate / inputRate).rounded(.up)))
        while true {
            let previousOffset = offset
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, inputStatus in
                guard offset < samples.count else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let count = min(Int(requested), Int(chunkSize), samples.count - offset)
                guard count > 0 else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                samples.withUnsafeBufferPointer { pointer in
                    inputChannel.update(from: pointer.baseAddress!.advanced(by: offset), count: count)
                }
                offset += count
                input.frameLength = AVAudioFrameCount(count)
                inputStatus.pointee = .haveData
                return input
            }

            if status == .error { throw error ?? ConversionError.stalled }
            result.append(contentsOf: UnsafeBufferPointer(start: outputChannel, count: Int(output.frameLength)))
            if status == .endOfStream { return result }
            if output.frameLength == 0 && offset == previousOffset { throw ConversionError.stalled }
        }
    }

    private enum ConversionError: LocalizedError {
        case invalidFormat
        case stalled

        var errorDescription: String? {
            switch self {
            case .invalidFormat: "The audio sample format could not be converted."
            case .stalled: "Audio conversion stopped before the recording could be transcribed."
            }
        }
    }
}
