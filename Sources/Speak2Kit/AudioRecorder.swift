import AVFoundation
import CoreAudio
import AudioToolbox

private let auhalInputCallback: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
    Unmanaged<AUHALCaptureContext>.fromOpaque(refCon).takeUnretainedValue()
        .render(flags: flags, timestamp: timestamp, bus: bus, frames: frames)
}

private final class AUHALCaptureContext: @unchecked Sendable {
    private let unit: AudioUnit
    private let input: AVAudioPCMBuffer
    private let captured: UnsafeMutableBufferPointer<Float>
    private let levelSource = DispatchSource.makeUserDataReplaceSource(queue: .main)
    private let levelInterval: Int
    private let levelFloorDB: Float

    // AUHAL serializes writes on its render thread. The recorder reads these
    // only after stopping and disposing the unit, so no lock is needed here.
    private(set) var count = 0
    private(set) var peakRMS: Float = 0
    private(set) var renderError: OSStatus = noErr
    private(set) var reachedLimit = false
    private var selectedChannel = 0
    private var framesSinceLevel = 0

    init(unit: AudioUnit, input: AVAudioPCMBuffer, sampleLimit: Int, levelFloorDB: Float, onLevel: @Sendable @escaping (Float) -> Void) {
        self.unit = unit
        self.input = input
        captured = .allocate(capacity: sampleLimit)
        // Touch the pages before starting the realtime callback.
        captured.initialize(repeating: 0)
        self.levelFloorDB = levelFloorDB
        levelInterval = max(1, Int(input.format.sampleRate / 30))
        levelSource.setEventHandler { [weak self] in
            guard let self else { return }
            let data = self.levelSource.data
            guard data > 0 else { return }
            onLevel(Float(bitPattern: UInt32(data - 1)))
        }
        levelSource.activate()
    }

    deinit {
        levelSource.cancel()
        captured.deinitialize()
        captured.deallocate()
    }

    func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, timestamp: UnsafePointer<AudioTimeStamp>, bus: UInt32, frames: UInt32) -> OSStatus {
        guard frames > 0 else { return noErr }
        guard frames <= input.frameCapacity else {
            if renderError == noErr { renderError = kAudioUnitErr_TooManyFramesToProcess }
            return kAudioUnitErr_TooManyFramesToProcess
        }

        input.frameLength = frames
        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, input.mutableAudioBufferList)
        guard status == noErr else {
            if renderError == noErr { renderError = status }
            return status
        }

        guard let level = AudioCaptureProcessing.preferredChannel(in: input, previousChannel: selectedChannel),
              let data = input.floatChannelData?[level.index] else { return noErr }
        selectedChannel = level.index
        peakRMS = max(peakRMS, level.rms)

        let frameCount = Int(input.frameLength)
        let toCopy = min(frameCount, captured.count - count)
        for index in 0..<toCopy {
            let sample = data[index]
            captured[count + index] = sample.isFinite ? sample : 0
        }
        count += toCopy
        reachedLimit = reachedLimit || toCopy < frameCount

        framesSinceLevel += frameCount
        if framesSinceLevel >= levelInterval {
            framesSinceLevel = 0
            let db = level.rms > 0 ? 20 * log10(level.rms) : -160
            let level = max(0, min(1, (db - levelFloorDB) / 35))
            levelSource.replace(data: UInt(level.bitPattern) + 1)
        }
        return noErr
    }

    var sampleRate: Double { input.format.sampleRate }

    func samplesAfterStopping() -> [Float] {
        Array(captured.prefix(count))
    }
}

public actor AudioRecorder {
    public init() {}

    private let targetSampleRate: Double = 16_000
    private let maxRecordingDuration: Double = 300
    private let maxNativeSamples = 16_000_000
    private let silenceThresholdDB: Float = -55
    private let minRecordingDuration: Double = 0.3
    private let shortAudioThreshold: Double = 1.5
    private let silencePaddingDuration: Double = 1.0

    private var audioUnit: AudioUnit?
    private var capture: AUHALCaptureContext?

    public func startRecording(deviceID requestedDeviceID: AudioDeviceID?, onLevelUpdate: @Sendable @escaping (Float) -> Void) throws {
        try Task.checkCancellation()
        guard audioUnit == nil else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            throw audioError(kAudio_ParamError, "Microphone access is unavailable. Check Privacy & Security → Microphone.")
        default:
            break
        }

        var pendingUnit: AudioUnit?
        var pendingCapture: AUHALCaptureContext?
        do {
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            guard let component = AudioComponentFindNext(nil, &description) else {
                throw audioError(kAudio_ParamError, "AUHAL is unavailable.")
            }
            try check(AudioComponentInstanceNew(component, &pendingUnit), "create AUHAL")
            guard let unit = pendingUnit else { throw audioError(kAudio_ParamError, "AUHAL returned no instance.") }

            var enabled: UInt32 = 1
            var disabled: UInt32 = 0
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enabled, 4), "enable AUHAL input")
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disabled, 4), "disable AUHAL output")

            var device = try requestedDeviceID ?? defaultInputDeviceID()
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "select input device")

            var hardware = AudioStreamBasicDescription()
            var formatSize = UInt32(MemoryLayout.size(ofValue: hardware))
            // Input scope describes the hardware. Output scope belongs to the client.
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &formatSize), "read hardware input format")
            let rate = hardware.mSampleRate
            guard rate.isFinite, rate > 0, hardware.mChannelsPerFrame > 0,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                             channels: hardware.mChannelsPerFrame, interleaved: false) else {
                throw audioError(kAudio_ParamError, "The input device has no valid audio format.")
            }

            var client = format.streamDescription.pointee
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, formatSize), "set AUHAL client format")

            var maxFrames: UInt32 = 0
            var framesSize = UInt32(MemoryLayout.size(ofValue: maxFrames))
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &framesSize), "read maximum AUHAL frame count")
            let deviceFrames = max(
                inputBufferFrames(on: device, property: kAudioDevicePropertyBufferFrameSize),
                inputBufferFrames(on: device, property: kAudioDevicePropertyUsesVariableBufferFrameSizes)
            )
            if deviceFrames > maxFrames {
                maxFrames = deviceFrames
                try check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, framesSize), "set maximum AUHAL frame count")
            }
            guard maxFrames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxFrames) else {
                throw audioError(kAudio_ParamError, "Could not allocate an input buffer for this device.")
            }

            let limit = Int(min(Double(maxNativeSamples), max(1, rate * maxRecordingDuration)))
            let context = AUHALCaptureContext(unit: unit, input: buffer, sampleLimit: limit,
                                              levelFloorDB: silenceThresholdDB, onLevel: onLevelUpdate)
            pendingCapture = context
            var callback = AURenderCallbackStruct(inputProc: auhalInputCallback, inputProcRefCon: Unmanaged.passUnretained(context).toOpaque())
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout.size(ofValue: callback))), "set AUHAL callback")
            try check(AudioUnitInitialize(unit), "initialize AUHAL")
            try check(AudioOutputUnitStart(unit), "start AUHAL")
            audioUnit = unit
            capture = context
            NSLog("[AudioDebug] AUHAL started: device=%u hardwareRate=%.0f channels=%u maxFrames=%u", device, rate, hardware.mChannelsPerFrame, maxFrames)
        } catch {
            withExtendedLifetime(pendingCapture) {
                if let pendingUnit { dispose(pendingUnit) }
            }
            throw error
        }
    }

    public func stopRecording() throws -> [Float]? {
        guard let completed = finishCapture() else { return nil }
        if completed.renderError != noErr {
            throw audioError(completed.renderError, "The audio input stopped delivering valid buffers. Check the selected microphone and retry.")
        }
        if completed.reachedLimit {
            throw audioError(kAudio_ParamError, "The recording exceeded the capture limit. Try a shorter recording.")
        }
        guard completed.count > 0 else {
            throw audioError(kAudio_ParamError, "The microphone delivered no audio. Check the selected input and Microphone permission.")
        }

        let duration = Double(completed.count) / completed.sampleRate
        let rmsDB = completed.peakRMS > 0 ? 20 * log10(completed.peakRMS) : -160
        NSLog("[AudioDebug] Captured %ld input frames (%.3f seconds), peak buffer RMS %.1f dBFS", completed.count, duration, rmsDB)
        guard duration >= minRecordingDuration, rmsDB >= silenceThresholdDB else { return nil }

        var samples = try AudioCaptureProcessing.resampleMono(completed.samplesAfterStopping(),
                                                               from: completed.sampleRate, to: targetSampleRate)
        if duration < shortAudioThreshold {
            samples.append(contentsOf: repeatElement(0, count: Int(silencePaddingDuration * targetSampleRate)))
        }
        return samples
    }

    public func cancelRecording() {
        _ = finishCapture()
    }

    private func finishCapture() -> AUHALCaptureContext? {
        let completed = capture
        if let audioUnit { dispose(audioUnit) }
        audioUnit = nil
        capture = nil
        return completed
    }

    private func dispose(_ unit: AudioUnit) {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private func inputBufferFrames(on device: AudioDeviceID, property: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: property, mScope: kAudioObjectPropertyScopeInput,
                                                mElement: kAudioObjectPropertyElementMain)
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: frames))
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &frames)
        return status == noErr ? frames : 0
    }

    private func defaultInputDeviceID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID), "read default input device")
        guard deviceID != kAudioObjectUnknown else { throw audioError(kAudioHardwareBadDeviceError, "No default input device is available.") }
        return deviceID
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw audioError(status, "Could not \(operation) (OSStatus \(status)).") }
    }

    private func audioError(_ status: OSStatus, _ message: String) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: message])
    }
}
