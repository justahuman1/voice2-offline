import CoreAudio
import Testing
@testable import Speak2Kit

struct AudioRecorderTests {
    @Test func defaultInputDeviceDeliversRenderedBuffers() async throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return }

        let recorder = AudioRecorder()
        let (stream, continuation) = AsyncStream<Float>.makeStream()

        try await recorder.startRecording(deviceID: deviceID) { level in
            continuation.yield(level)
        }
        defer { continuation.finish() }

        let receivedFirstBuffer = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        await recorder.cancelRecording()
        #expect(receivedFirstBuffer, "AUHAL input callback must render audio frames without OSStatus -10863")
    }
}
