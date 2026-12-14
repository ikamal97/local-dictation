import Foundation

/// One dictation take. While the key is held, audio is cut at natural pauses and each
/// segment is transcribed and cleaned in the background, so on release only the last
/// segment is still pending.
final class Dictation {
    private(set) var mode: PromptMode
    private let audio: any AudioCaptureSource
    private let transcriber: Transcriber
    private let cleaner: Cleaner
    private let rules: TextRules
    private let cleanupEnabled: Bool
    private var keepAudio: Bool

    private let startIndex: Int
    /// End of the pre-roll; audio past this index was recorded during the take.
    private let liveIndex: Int
    /// Text around the cursor, filled in shortly after the take starts.
    var context = DictationContext()
    /// Length of the recorded audio, set when the take finishes.
    private(set) var audioSeconds = 0.0
    /// True when the microphone delivered nothing during the take.
    private(set) var noAudio = false
    /// True when sustained speech was detected in the live portion of the take.
    private(set) var hasDetectedSpeech = false
    /// The take's audio and per-segment results, kept when `keepAudio` or an audio prompt mode is set.
    private(set) var takeAudio: [Float] = []
    private(set) var segments: [TakeRecord.Segment] = []
    private var committed: Int
    private var pipeline: Task<[Segment], Never>?
    private var segmentTimer: Timer?
    private var segmentCount = 0

    private static let frame = 480                 // 30 ms at 16 kHz
    private let minSegmentSeconds = 4.0
    private let pauseFrames = 20            // 600 ms of quiet ends a segment
    /// Earlier segments the cleanup model sees when cleaning the next one.
    private static let contextSegments = 2

    private struct Segment {
        /// Recognized text, as the speech model returned it.
        var asr: String
        /// Recognized text with fillers removed.
        var raw: String
        /// Whether `raw` continues the previous segment's sentence.
        var continues: Bool
        /// Cleaned text.
        var text: String
        /// Sample range within the take.
        var range: Range<Int>
        var asrMs = 0
        var cleanupMs = 0
    }

    init(
        audio: any AudioCaptureSource,
        transcriber: Transcriber,
        cleaner: Cleaner,
        rules: TextRules,
        cleanupEnabled: Bool,
        keepAudio: Bool = false,
        mode: PromptMode = .transcript
    ) {
        self.mode = mode
        self.audio = audio
        self.transcriber = transcriber
        self.cleaner = cleaner
        self.rules = rules
        self.cleanupEnabled = cleanupEnabled
        self.keepAudio = keepAudio || mode.capturesAudioPrompt
        startIndex = audio.beginTake()
        liveIndex = audio.currentIndex
        committed = startIndex
        if mode.transcribesText {
            segmentTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.cutAtPause()
            }
        }
    }

    func upgradeMode(to newMode: PromptMode) {
        guard mode == .transcript, newMode != .transcript else { return }
        mode = newMode
        keepAudio = true
        if !newMode.transcribesText {
            segmentTimer?.invalidate()
            segmentTimer = nil
            pipeline?.cancel()
            pipeline = nil
        }
    }

    func cancel() {
        segmentTimer?.invalidate()
        pipeline?.cancel()
        takeAudio = []
        audio.endTake()
    }

    /// Release the shared capture buffer before another key-down can start a take.
    func stopRecording() {
        segmentTimer?.invalidate()
        let end = audio.currentIndex
        audioSeconds = Double(end - startIndex) / AudioCapture.sampleRate
        // Pre-roll alone is a stalled microphone, and the model would hallucinate on it ("Yeah.").
        if end - liveIndex < Int(0.1 * AudioCapture.sampleRate) {
            Log.info("dictation: no audio arrived from the microphone")
            audio.endTake()
            noAudio = true
            return
        }
        if mode.transcribesText {
            enqueue(from: committed, to: end)
        }
        if keepAudio {
            let captured = audio.slice(from: startIndex, to: end)
            let preRoll = max(0, liveIndex - startIndex)
            hasDetectedSpeech = Self.hasSpeech(captured, preRoll: preRoll)
            if mode == .audioOnly && !hasDetectedSpeech {
                takeAudio = []
                Log.info("audio-prompt: skipped silent take")
            } else {
                takeAudio = captured
            }
        }
        audio.endTake()
    }

    func finish() async -> String {
        guard !noAudio, mode.transcribesText else { return "" }
        let parts = await pipeline?.value ?? []
        segments = parts.map {
            .init(start: $0.range.lowerBound, end: $0.range.upperBound, asr: $0.asr, text: $0.text,
                  asrMs: $0.asrMs, cleanupMs: $0.cleanupMs)
        }
        return rules.applyDictionary(parts.map(\.text).filter { !$0.isEmpty }.joined(separator: " "))
    }

    private static func frameRMS(_ samples: ArraySlice<Float>) -> [Float] {
        stride(from: samples.startIndex, to: samples.endIndex - frame + 1, by: frame).map { i in
            var sum: Float = 0
            for s in samples[i..<i + frame] { sum += s * s }
            return (sum / Float(frame)).squareRoot()
        }
    }

    /// Require 120 ms of activity within 180 ms. A key click or the recording
    /// chime can exceed the level threshold briefly even on a silent take.
    static func hasSpeech(_ samples: [Float], preRoll: Int) -> Bool {
        let levels = frameRMS(samples.dropFirst(preRoll))
        var active = 0
        for i in levels.indices {
            if levels[i] > 0.005 { active += 1 }
            if i >= 6 && levels[i - 6] > 0.005 { active -= 1 }
            if active >= 4 { return true }
        }
        return false
    }

    private func cutAtPause() {
        let frame = Self.frame
        let now = audio.currentIndex
        let minLen = Int(minSegmentSeconds * AudioCapture.sampleRate)
        guard now - committed > minLen + pauseFrames * frame else { return }
        let window = audio.slice(from: committed, to: now)
        let energies = Self.frameRMS(window[...])
        guard !energies.isEmpty else { return }
        let sorted = energies.sorted()
        let floor = sorted[sorted.count / 10]
        let threshold = max(0.004, floor * 3)

        var run = 0
        for (i, e) in energies.enumerated() {
            run = e < threshold ? run + 1 : 0
            let frameStart = i * frame
            if run >= pauseFrames, frameStart >= minLen {
                let cut = committed + (i - run / 2) * frame
                enqueue(from: committed, to: cut)
                committed = cut
                return
            }
        }
    }

    private func enqueue(from: Int, to: Int) {
        guard to - from > Int(0.2 * AudioCapture.sampleRate) else { return }
        let samples = audio.slice(from: from, to: to)
        // Keep pre-roll for recognition, but only live audio can trigger it.
        guard Self.hasSpeech(samples, preRoll: max(0, liveIndex - from)) else {
            Log.info("segment skipped: no sustained speech")
            return
        }
        let previous = pipeline
        let range = (from - startIndex)..<(to - startIndex)
        let index = segmentCount
        segmentCount += 1
        let (transcriber, cleaner, cleanupEnabled) = (self.transcriber, self.cleaner, self.cleanupEnabled)
        pipeline = Task.detached(priority: .userInitiated) {
            var parts = await previous?.value ?? []
            let t0 = nowMs()
            guard let asr = try? await transcriber.transcribe(samples), !asr.isEmpty else { return parts }
            let t1 = nowMs()
            let first = !parts.contains { !$0.text.isEmpty }
            let raw = TextRules.stripFillers(asr, capitalize: first)
            // Kept with empty text so a saved take still shows what the model heard.
            guard !raw.isEmpty else {
                parts.append(Segment(asr: asr, raw: "", continues: false, text: "", range: range, asrMs: Int(t1 - t0)))
                return parts
            }
            let continues = first ? false : await MainActor.run { TextRules.continuesSentence(raw) }
            var segment = Segment(asr: asr, raw: raw, continues: continues, text: raw, range: range, asrMs: Int(t1 - t0))

            if cleanupEnabled {
                // Clean as a continuation of the last few segments, so the boundary is
                // punctuated and fillers are dropped as if the model saw the whole take.
                let earlier = parts.indices.filter { !parts[$0].text.isEmpty }.suffix(Self.contextSegments)
                let joined = TextRules.joinSegments(earlier.map { (parts[$0].raw, parts[$0].continues) } + [(raw, continues)])
                if let last = earlier.last {
                    let output = TextRules.openEnded(earlier.map { parts[$0].text }.joined(separator: " "))
                    // Joining only changes the new segment's first letter, so it keeps its length.
                    let input = String(joined.dropLast(raw.count + 1))
                    if let cleaned = cleaner.clean(String(joined.suffix(raw.count)), after: (input, output)) {
                        (parts[last].text, segment.text) = TextRules.splice(previous: parts[last].text, continuation: cleaned)
                    }
                } else if let cleaned = cleaner.clean(raw) {
                    segment.text = cleaned
                }
                segment.text = TextRules.stripFillers(segment.text, capitalize: first)
            }
            segment.cleanupMs = Int(nowMs() - t1)
            Log.info("segment \(index): \(String(format: "%.1f", Double(samples.count) / 16_000)) s audio, asr \(segment.asrMs) ms, cleanup \(segment.cleanupMs) ms")
            parts.append(segment)
            return parts
        }
    }
}
