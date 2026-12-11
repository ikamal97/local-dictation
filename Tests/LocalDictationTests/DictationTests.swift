import Testing
@testable import LocalDictation

struct DictationTests {
    private func frames(_ levels: [Float]) -> [Float] {
        levels.flatMap { Array(repeating: $0, count: 480) }
    }

    @Test func ignoresBriefKeyDownNoiseAndSilence() {
        // Approximate 30 ms RMS levels from a silent take decoded as "Thank you."
        let noise = frames([0.0119, 0.0116, 0.0054, 0.0038, 0.0022, 0.0019, 0.002, 0.0036])
        #expect(!Dictation.hasSpeech(noise + frames([0, 0, 0, 0]), preRoll: 0))
        #expect(!Dictation.hasSpeech(frames([0.02, 0.02, 0, 0, 0, 0, 0.02, 0.02]), preRoll: 0))
    }

    @Test func preRollAloneCannotTriggerRecognition() {
        let prior = frames(Array(repeating: 0.04, count: 10))
        #expect(!Dictation.hasSpeech(prior + frames([0, 0, 0, 0]), preRoll: prior.count))
        #expect(Dictation.hasSpeech(prior + frames([0.009, 0.006, 0, 0, 0.007, 0.01]), preRoll: prior.count))
    }
}
