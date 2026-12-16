import AVFoundation
import Testing
@testable import LocalDictation

struct AudioCaptureTests {
    private let mac = AudioCapture.InputDevice(id: 1, uid: "mac", name: "Mac", isBuiltIn: true, isBluetooth: false)
    private let pods = AudioCapture.InputDevice(id: 2, uid: "pods", name: "Pods", isBuiltIn: false, isBluetooth: true)

    @Test func builtInMicSurvivesAirPodsConnectingAndDisconnecting() {
        for devices in [[mac], [pods, mac], [mac, pods], [mac]] {
            #expect(AudioCapture.selectedInput(devices, preferred: nil) == mac)
        }
    }

    @Test func explicitBluetoothChoiceFallsBackAndReturns() {
        #expect(AudioCapture.selectedInput([mac, pods], preferred: pods.uid) == pods)
        #expect(AudioCapture.selectedInput([mac], preferred: pods.uid) == mac)
        #expect(AudioCapture.selectedInput([pods, mac], preferred: pods.uid) == pods)
    }

    @Test func zeroFilledStreamRecoversButQuietRoomDoesNotRestart() {
        var health = AudioCapture.InputHealth()
        let start = Date()
        health.observe(rms: 0.000001, at: start)
        #expect(!health.needsRestart(at: start))
        #expect(health.needsRestart(at: start.addingTimeInterval(0.6)))
        let later = start.addingTimeInterval(3)
        health.observe(rms: 0, at: later)
        #expect(health.needsRestart(at: later))
        health.observe(rms: 0.000001, at: later)
        #expect(!health.needsRestart(at: later))
    }

    @Test func copiesCaptureSamplesWithoutChangingSpeechLevels() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let source = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        source.frameLength = 320
        let samples = try #require(source.floatChannelData?[0])
        for i in 0..<320 { samples[i] = Float(i - 160) / 320 }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 320,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample)
        try #require(status == noErr)
        let buffer = try #require(sample)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: source.audioBufferList) == noErr)
        try #require(CMSampleBufferSetDataReady(buffer) == noErr)
        let result = try #require(AudioCapture.pcmBuffer(buffer))
        #expect(result.frameLength == 320)
        let copied = try #require(result.floatChannelData?[0])
        #expect(Array(UnsafeBufferPointer(start: copied, count: 320)) == Array(UnsafeBufferPointer(start: samples, count: 320)))
    }
}
