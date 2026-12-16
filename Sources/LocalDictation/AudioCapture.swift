import AVFoundation
import CoreAudio
import Foundation

/// Minimal capture interface used by `Dictation`, allowing offline synthetic-audio tests.
protocol AudioCaptureSource: AnyObject {
    var currentIndex: Int { get }
    func beginTake() -> Int
    func slice(from: Int, to: Int) -> [Float]
    func endTake()
}

/// Keeps the built-in microphone open and buffers 16 kHz mono audio, so a
/// dictation can start without waiting for any audio device to spin up.
///
/// While idle only the last `preRollSeconds` are kept. `beginTake()` returns the
/// sample index where the take starts (including pre-roll); samples are then
/// retained until `endTake()`.
final class AudioCapture: AudioCaptureSource {
    static let sampleRate: Double = 16_000
    private let preRollSeconds = 0.3

    private var session: AVCaptureSession?
    private var receiver: Receiver?
    private var activeUID: String?
    private var started = false
    private let delivery = DispatchQueue(label: "LocalDictation.mic", qos: .userInitiated)

    private let lock = NSLock()
    /// Buffered samples; `base` is the absolute index of `samples[0]`.
    private var samples: [Float] = []
    private var base = 0
    private var takeStart: Int?
    private var latestLevel: Float = 0
    private var health = InputHealth()

    struct InputHealth {
        private var lastBuffer = Date.distantPast
        private var lastSignal = Date.distantPast

        mutating func observe(rms: Float, at now: Date) {
            lastBuffer = now
            if rms > 0 { lastSignal = now }
        }

        func needsRestart(at now: Date) -> Bool {
            // A broken route may keep supplying perfectly zero-filled buffers.
            // Quiet room noise counts as signal independently of speech detection.
            now.timeIntervalSince(lastBuffer) > 0.5 || now.timeIntervalSince(lastSignal) > 2
        }
    }

    /// RMS of the most recent audio buffer (0...1), for the level meter.
    var level: Float {
        lock.lock(); defer { lock.unlock() }
        return latestLevel
    }

    private var errorObserver: NSObjectProtocol?

    /// Screencast mode: launching with LOCALDICTATION_DEMO_AUDIO=/path/to/speech.wav replaces
    /// the microphone with that file, played in real time from the start of each take.
    private let demoAudio = ProcessInfo.processInfo.environment["LOCALDICTATION_DEMO_AUDIO"].flatMap(AudioCapture.load)
    private var demoTimer: DispatchSourceTimer?

    var hasDemoAudio: Bool { demoAudio != nil }

    /// UID of the input device to use; nil means the built-in microphone.
    var preferredDeviceUID: String? {
        didSet { if started && oldValue != preferredDeviceUID { restart() } }
    }

    func start() throws {
        guard !hasDemoAudio, !started else { return }
        started = true
        watchDevices()
        try startSession()
    }

    static func selectedInput(_ devices: [InputDevice], preferred: String?) -> InputDevice? {
        devices.first { $0.uid == preferred } ?? devices.first { $0.isBuiltIn }
    }

    private var pendingDeviceRestart: DispatchWorkItem?

    // A change to playback or the system default does not invalidate a device-specific input.
    private func watchDevices() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            self?.scheduleDeviceRestart()
        }
    }

    private func scheduleDeviceRestart() {
        pendingDeviceRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if session?.isRunning != true || selectedDevice()?.uniqueID != activeUID { restart() }
        }
        pendingDeviceRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func restart() {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        session?.stopRunning()
        delivery.sync {} // Drain callbacks before accepting samples from a new device.
        session = nil
        receiver = nil
        activeUID = nil
        do { try startSession() } catch { Log.info("audio: restart failed: \(error)") }
    }

    // Use an explicit input, independent of the default duplex audio graph. AirPods
    // can switch sample rates or become the default without changing our stream.
    private func selectedDevice() -> AVCaptureDevice? {
        let target = Self.selectedInput(Self.inputDevices(), preferred: preferredDeviceUID)
        if let target { return AVCaptureDevice(uniqueID: target.uid) }
        return AVCaptureDevice.default(for: .audio)
    }

    private func startSession() throws {
        guard let device = selectedDevice() else { throw CaptureError.unavailable }
        let input = try AVCaptureDeviceInput(device: device)
        let capture = AVCaptureSession()
        guard capture.canAddInput(input) else { throw CaptureError.unavailable }
        capture.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false
        ]
        let sink = Receiver()
        sink.owner = self
        output.setSampleBufferDelegate(sink, queue: delivery)
        guard capture.canAddOutput(output) else { throw CaptureError.unavailable }
        capture.addOutput(output)
        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: capture, queue: .main
        ) { [weak self] _ in
            Log.info("audio: capture session error")
            self?.scheduleDeviceRestart()
        }
        receiver = sink
        session = capture
        activeUID = device.uniqueID
        lock.lock()
        health = InputHealth()
        lock.unlock()
        capture.startRunning()
        guard capture.isRunning else { throw CaptureError.unavailable }
        Log.info("audio: capturing from \(device.localizedName)")
    }

    private enum CaptureError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Unable to start the selected microphone" }
    }

    private final class Receiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        weak var owner: AudioCapture?
        private var reportedSignal = false
        private var reportedError = false

        func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let pcm = AudioCapture.pcmBuffer(sample), let data = pcm.floatChannelData else {
                if !reportedError { Log.info("audio: unexpected microphone buffer format"); reportedError = true }
                return
            }
            withExtendedLifetime(pcm) {
                let chunk = UnsafeBufferPointer(start: data[0], count: Int(pcm.frameLength))
                owner?.consume(chunk)
                if !reportedSignal && chunk.contains(where: { $0 != 0 }) {
                    reportedSignal = true
                    Log.info("audio: received nonzero 16 kHz mono samples")
                }
            }
        }
    }

    static func pcmBuffer(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        let count = sample.numSamples
        guard count > 0, let description = sample.formatDescription else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount == 1,
              format.sampleRate == sampleRate,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))
        else { return nil }
        pcm.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                  into: pcm.mutableAudioBufferList) == noErr else { return nil }
        return pcm
    }

    private func consume(_ chunk: UnsafeBufferPointer<Float>) {
        var sum: Float = 0
        for s in chunk { sum += s * s }
        let rms = (sum / Float(chunk.count)).squareRoot()

        lock.lock()
        latestLevel = rms
        health.observe(rms: rms, at: Date())
        samples.append(contentsOf: chunk)
        if takeStart == nil {
            let keep = Int(preRollSeconds * Self.sampleRate)
            if samples.count > keep * 4 {
                let drop = samples.count - keep
                samples.removeFirst(drop)
                base += drop
            }
        }
        lock.unlock()
    }

    /// Marks the start of a take, including pre-roll. Returns the absolute start index.
    func beginTake() -> Int {
        lock.lock()
        let stalled = health.needsRestart(at: Date())
        lock.unlock()
        if demoAudio == nil && stalled {
            Log.info("audio: stalled or zero-filled input, restarting")
            restart()
        }
        lock.lock(); defer { lock.unlock() }
        let end = base + samples.count
        let start = max(base, end - Int(preRollSeconds * Self.sampleRate))
        takeStart = start
        if let demoAudio { playDemo(demoAudio) }
        return start
    }

    /// Absolute index one past the newest buffered sample.
    var currentIndex: Int {
        lock.lock(); defer { lock.unlock() }
        return base + samples.count
    }

    /// Copies samples in the absolute range [from, to).
    func slice(from: Int, to: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let lo = max(from - base, 0), hi = min(to - base, samples.count)
        guard hi > lo else { return [] }
        return Array(samples[lo..<hi])
    }

    func endTake() {
        demoTimer?.cancel()
        demoTimer = nil
        lock.lock(); defer { lock.unlock() }
        takeStart = nil
    }

    // MARK: - Demo audio

    private func playDemo(_ audio: [Float]) {
        let chunk = Int(Self.sampleRate / 50)  // 20 ms
        var position = 0
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let end = min(position + chunk, audio.count)
            var samples = position < end ? Array(audio[position..<end]) : []
            samples += [Float](repeating: 0, count: chunk - samples.count)
            position += chunk
            let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(chunk)).squareRoot()
            self.lock.lock()
            self.samples.append(contentsOf: samples)
            self.latestLevel = rms
            self.lock.unlock()
        }
        demoTimer = timer
        timer.resume()
    }

    private static func load(_ path: String) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: input)) != nil,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(file.length) * sampleRate / file.processingFormat.sampleRate) + 1024)
        else { return nil }
        var fed = false
        converter.convert(to: output, error: nil) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        Log.info("audio: demo mode, playing \(path) instead of the microphone")
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }

    // MARK: - Device lookup

    struct InputDevice: Identifiable, Hashable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let isBuiltIn: Bool
        let isBluetooth: Bool
    }

    static func inputDevices() -> [InputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            var sAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain)
            var sSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &sAddr, 0, nil, &sSize) == noErr, sSize > 0 else { return nil }
            let transport: UInt32 = property(id, kAudioDevicePropertyTransportType) ?? 0
            guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return InputDevice(
                id: id, uid: uid, name: stringProperty(id, kAudioObjectPropertyName) ?? "Unknown",
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        }
    }

    private static func stringProperty(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func property<T>(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer) == noErr else { return nil }
        return pointer.pointee
    }
}
