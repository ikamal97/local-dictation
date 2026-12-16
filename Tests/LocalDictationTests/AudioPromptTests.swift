import AppKit
import Foundation
import Testing
@testable import LocalDictation

private final class FakeAudioCapture: AudioCaptureSource {
    var samples: [Float] = []
    private var preRollCount = 0
    private(set) var endTakeCount = 0

    init(preRoll: [Float] = []) {
        samples = preRoll
        preRollCount = preRoll.count
    }

    var currentIndex: Int { samples.count }

    func beginTake() -> Int {
        max(0, samples.count - preRollCount)
    }

    func append(_ chunk: [Float]) {
        samples.append(contentsOf: chunk)
    }

    func slice(from: Int, to: Int) -> [Float] {
        let lo = max(from, 0)
        let hi = min(to, samples.count)
        guard hi > lo else { return [] }
        return Array(samples[lo..<hi])
    }

    func endTake() {
        endTakeCount += 1
    }
}

private func syntheticSpeech(seconds: Double = 0.6, sampleRate: Int = 16_000, amplitude: Float = 0.25) -> [Float] {
    let count = Int(seconds * Double(sampleRate))
    return (0..<count).map { i in
        sin(2 * .pi * 440 * Float(i) / Float(sampleRate)) * amplitude
    }
}

struct AudioPromptTests {
    // MARK: - Opt-in defaults & mode resolution

    @Test func defaultFnModeAlwaysStaysTranscriptWhenOptedOut() {
        #expect(PromptMode.effectiveFnMode(audioPromptEnabled: false, configured: .transcript) == .transcript)
        #expect(PromptMode.effectiveFnMode(audioPromptEnabled: false, configured: .audioOnly) == .transcript)
        #expect(PromptMode.effectiveFnMode(audioPromptEnabled: false, configured: .hybrid) == .transcript)
    }

    @Test func optedInFnModeHonorsConfiguredMode() {
        #expect(PromptMode.effectiveFnMode(audioPromptEnabled: true, configured: .transcript) == .transcript)
        #expect(PromptMode.effectiveFnMode(audioPromptEnabled: true, configured: .audioOnly) == .audioOnly)
        #expect(PromptMode.effectiveFnMode(audioPromptEnabled: true, configured: .hybrid) == .hybrid)
    }

    @MainActor
    @Test func appModelPreservesOptOutDefaultsAndPersistsOptInSettings() throws {
        let suiteName = "com.idreeskamal.localdictation.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("model-history-\(UUID().uuidString).sqlite")
        let dictURL = FileManager.default.temporaryDirectory.appendingPathComponent("model-dict-\(UUID().uuidString).json")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dbURL)
            try? FileManager.default.removeItem(at: dictURL)
        }

        let model = AppModel(
            defaults: defaults,
            history: HistoryStore(url: dbURL, recordingsDirectory: dbURL.appendingPathExtension("recordings")),
            dictionary: DictionaryStore(url: dictURL)
        )
        #expect(!model.audioPromptEnabled)
        #expect(model.defaultPromptMode == .transcript)
        #expect(model.effectiveFnMode == .transcript)
        #expect(model.autoCopyAudioPrompt)
        #expect(model.saveHistory)
        #expect(!model.saveAudio)

        // Even if defaultPromptMode is changed while opted out, Fn stays Transcript.
        model.defaultPromptMode = .hybrid
        #expect(model.effectiveFnMode == .transcript)

        // Opting in activates the chosen mode and persists across launches.
        model.audioPromptEnabled = true
        model.autoCopyAudioPrompt = false
        #expect(model.effectiveFnMode == .hybrid)

        let reloaded = AppModel(
            defaults: defaults,
            history: HistoryStore(url: dbURL, recordingsDirectory: dbURL.appendingPathExtension("recordings")),
            dictionary: DictionaryStore(url: dictURL)
        )
        #expect(reloaded.audioPromptEnabled)
        #expect(reloaded.defaultPromptMode == .hybrid)
        #expect(reloaded.effectiveFnMode == .hybrid)
        #expect(!reloaded.autoCopyAudioPrompt)

        // Opting back out restores pure Transcript Fn behavior immediately.
        reloaded.audioPromptEnabled = false
        #expect(reloaded.effectiveFnMode == .transcript)
    }

    // MARK: - Completion plan matrix

    @Test func completionPlanPreservesTranscriptDefaults() {
        let withHistory = PromptCompletionPlan.evaluate(
            mode: .transcript, noAudio: false, hasDetectedSpeech: true,
            fittedText: "Ship it.", hasAudioSamples: true, saveHistory: true, saveAudio: true
        )
        #expect(withHistory == .deliver(insertText: true, saveAudioPrompt: false, recordHistory: true, recordTestingAudio: true))

        let withoutHistory = PromptCompletionPlan.evaluate(
            mode: .transcript, noAudio: false, hasDetectedSpeech: true,
            fittedText: "Ship it.", hasAudioSamples: true, saveHistory: false, saveAudio: true
        )
        #expect(withoutHistory == .deliver(insertText: true, saveAudioPrompt: false, recordHistory: false, recordTestingAudio: false))

        let empty = PromptCompletionPlan.evaluate(
            mode: .transcript, noAudio: false, hasDetectedSpeech: false,
            fittedText: "   ", hasAudioSamples: true, saveHistory: true, saveAudio: false
        )
        #expect(empty == .noSpeech)
    }

    @Test func completionPlanAudioOnlyNeverInsertsTextOrWritesHistory() {
        let ok = PromptCompletionPlan.evaluate(
            mode: .audioOnly, noAudio: false, hasDetectedSpeech: true,
            fittedText: "", hasAudioSamples: true, saveHistory: true, saveAudio: true
        )
        #expect(ok == .deliver(insertText: false, saveAudioPrompt: true, recordHistory: false, recordTestingAudio: false))

        let silent = PromptCompletionPlan.evaluate(
            mode: .audioOnly, noAudio: false, hasDetectedSpeech: false,
            fittedText: "", hasAudioSamples: true, saveHistory: true, saveAudio: true
        )
        #expect(silent == .noSpeech)

        let stalled = PromptCompletionPlan.evaluate(
            mode: .audioOnly, noAudio: true, hasDetectedSpeech: true,
            fittedText: "", hasAudioSamples: true, saveHistory: true, saveAudio: true
        )
        #expect(stalled == .noAudio)
    }

    @Test func completionPlanHybridHandlesNormalHistoryOffAndTranscriptFallback() {
        let normal = PromptCompletionPlan.evaluate(
            mode: .hybrid, noAudio: false, hasDetectedSpeech: true,
            fittedText: "Review this trace.", hasAudioSamples: true, saveHistory: true, saveAudio: true
        )
        #expect(normal == .deliver(insertText: true, saveAudioPrompt: true, recordHistory: true, recordTestingAudio: true))

        let historyOff = PromptCompletionPlan.evaluate(
            mode: .hybrid, noAudio: false, hasDetectedSpeech: true,
            fittedText: "Review this trace.", hasAudioSamples: true, saveHistory: false, saveAudio: true
        )
        #expect(historyOff == .deliver(insertText: true, saveAudioPrompt: true, recordHistory: false, recordTestingAudio: false))

        // ASR failed or returned empty, but real speech audio was captured: still hand off WAV.
        let asrFallback = PromptCompletionPlan.evaluate(
            mode: .hybrid, noAudio: false, hasDetectedSpeech: true,
            fittedText: "", hasAudioSamples: true, saveHistory: true, saveAudio: false
        )
        #expect(asrFallback == .deliver(insertText: false, saveAudioPrompt: true, recordHistory: false, recordTestingAudio: false))
    }

    // MARK: - Dictation capture modes, cancel & failures (synthetic audio only)

    @Test func audioOnlyTakeCapturesSyntheticAudioWithoutASR() async {
        let capture = FakeAudioCapture(preRoll: [Float](repeating: 0, count: 4_800))
        let rules = TextRules(dictionaryURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).json"))
        let dictation = Dictation(
            audio: capture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules,
            cleanupEnabled: false, keepAudio: false, mode: .audioOnly
        )
        capture.append(syntheticSpeech(seconds: 0.5))
        dictation.stopRecording()

        let text = await dictation.finish()
        #expect(text.isEmpty)
        #expect(!dictation.noAudio)
        #expect(dictation.hasDetectedSpeech)
        #expect(dictation.takeAudio.count == 4_800 + 8_000)
        #expect(capture.endTakeCount == 1)
    }

    @Test func audioOnlySkipsSilentOrStalledTakesAndCancelDropsAudio() async {
        let rules = TextRules(dictionaryURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).json"))

        // Silent take
        let silentCapture = FakeAudioCapture(preRoll: [Float](repeating: 0, count: 1_600))
        let silent = Dictation(audio: silentCapture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules, cleanupEnabled: false, mode: .audioOnly)
        silentCapture.append([Float](repeating: 0, count: 8_000))
        silent.stopRecording()
        #expect(!silent.noAudio)
        #expect(!silent.hasDetectedSpeech)
        #expect(silent.takeAudio.isEmpty)

        // Stalled mic (no live samples past pre-roll)
        let stalledCapture = FakeAudioCapture(preRoll: [Float](repeating: 0.2, count: 4_800))
        let stalled = Dictation(audio: stalledCapture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules, cleanupEnabled: false, mode: .audioOnly)
        stalled.stopRecording()
        #expect(stalled.noAudio)
        #expect(stalled.takeAudio.isEmpty)

        // Cancelled take drops audio and ends capture cleanly
        let cancelCapture = FakeAudioCapture()
        let cancelled = Dictation(audio: cancelCapture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules, cleanupEnabled: false, mode: .audioOnly)
        cancelCapture.append(syntheticSpeech(seconds: 0.4))
        cancelled.cancel()
        #expect(cancelled.takeAudio.isEmpty)
        #expect(cancelCapture.endTakeCount == 1)
        #expect(await cancelled.finish().isEmpty)
    }

    @Test func hybridPreservesAudioWhenASRIsUnavailableAndTranscriptModeDoesNotRetainAudioByDefault() async {
        let rules = TextRules(dictionaryURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).json"))

        // Hybrid captures audio even when keepAudio (accuracy testing) is false, and survives unloaded ASR.
        let hybridCapture = FakeAudioCapture()
        let hybrid = Dictation(
            audio: hybridCapture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules,
            cleanupEnabled: false, keepAudio: false, mode: .hybrid
        )
        hybridCapture.append(syntheticSpeech(seconds: 0.5))
        hybrid.stopRecording()
        let hybridText = await hybrid.finish()
        #expect(hybridText.isEmpty)
        #expect(hybrid.hasDetectedSpeech)
        #expect(!hybrid.takeAudio.isEmpty)

        // Default transcript mode with keepAudio == false does not retain takeAudio.
        let transcriptCapture = FakeAudioCapture()
        let transcript = Dictation(
            audio: transcriptCapture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules,
            cleanupEnabled: false, keepAudio: false, mode: .transcript
        )
        transcriptCapture.append(syntheticSpeech(seconds: 0.5))
        transcript.stopRecording()
        _ = await transcript.finish()
        #expect(transcript.takeAudio.isEmpty)
    }

    // MARK: - Temporary WAV lifetime, privacy (history off), and failures

    @Test func storeWritesValidWAVAndExpiresAfterTTL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = AudioPromptStore(directory: dir, now: { now })

        let prompt = try store.save(
            samples: syntheticSpeech(seconds: 0.25),
            durationSeconds: 0.25,
            mode: .audioOnly,
            saveHistory: true
        )
        #expect(FileManager.default.fileExists(atPath: prompt.url.path))
        #expect(store.activePrompt() == prompt)

        let data = try Data(contentsOf: prompt.url)
        #expect(String(decoding: data[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt ")
        #expect(data.count == 44 + 4_000 * 2)

        // Still valid before 15 minutes
        now = now.addingTimeInterval(14 * 60)
        #expect(store.activePrompt() == prompt)

        // Expired at 15 minutes: auto-removed from disk
        now = now.addingTimeInterval(61)
        #expect(store.activePrompt() == nil)
        #expect(!FileManager.default.fileExists(atPath: prompt.url.path))
    }

    @Test func historyOffEnforcesSingleFileAndShorterTTL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-priv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = AudioPromptStore(directory: dir, now: { now })

        let first = try store.save(samples: syntheticSpeech(seconds: 0.2), durationSeconds: 0.2, mode: .audioOnly, saveHistory: false)
        #expect(FileManager.default.fileExists(atPath: first.url.path))

        now = now.addingTimeInterval(10)
        let second = try store.save(samples: syntheticSpeech(seconds: 0.2), durationSeconds: 0.2, mode: .hybrid, transcript: "Hi", saveHistory: false)
        // History off keeps only 1 ephemeral WAV; first is deleted immediately.
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
        #expect(FileManager.default.fileExists(atPath: second.url.path))

        // History off expires after 5 minutes.
        now = now.addingTimeInterval(5 * 60 + 1)
        #expect(store.activePrompt() == nil)
        #expect(!FileManager.default.fileExists(atPath: second.url.path))
    }

    @Test func togglingHistoryOffTightensExistingTTLAndFileCount() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-toggle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = AudioPromptStore(directory: dir, now: { now })

        let older = try store.save(samples: syntheticSpeech(seconds: 0.15), durationSeconds: 0.15, mode: .audioOnly, saveHistory: true)
        now = now.addingTimeInterval(30)
        let newer = try store.save(samples: syntheticSpeech(seconds: 0.15), durationSeconds: 0.15, mode: .hybrid, saveHistory: true)
        #expect(FileManager.default.fileExists(atPath: older.url.path))
        #expect(FileManager.default.fileExists(atPath: newer.url.path))

        // User turns history off 1 minute after `newer`: older file is removed immediately and newer's TTL is tightened to 5 min.
        now = now.addingTimeInterval(60)
        store.prune(saveHistory: false)
        #expect(!FileManager.default.fileExists(atPath: older.url.path))
        #expect(FileManager.default.fileExists(atPath: newer.url.path))
        let tightened = try #require(store.activePrompt())
        #expect(tightened.expiresAt == newer.createdAt.addingTimeInterval(store.policy.ttlWhenHistoryOff))

        // 4 minutes + 1 second later (total 5m01s from creation): expired and deleted.
        now = now.addingTimeInterval(4 * 60 + 1)
        #expect(store.activePrompt() == nil)
        #expect(!FileManager.default.fileExists(atPath: newer.url.path))
    }

    @Test func storeHandlesEmptyAudioWriteFailureDiscardAndPurgeAll() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-ops-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AudioPromptStore(directory: dir)

        #expect(throws: AudioPromptError.emptyAudio) {
            try store.save(samples: [], durationSeconds: 0, mode: .audioOnly, saveHistory: true)
        }

        let a = try store.save(samples: syntheticSpeech(seconds: 0.1), durationSeconds: 0.1, mode: .audioOnly, saveHistory: true)
        let b = try store.save(samples: syntheticSpeech(seconds: 0.1), durationSeconds: 0.1, mode: .audioOnly, saveHistory: true)
        store.discardLatest()
        #expect(store.activePrompt() == nil)
        #expect(!FileManager.default.fileExists(atPath: b.url.path))
        #expect(FileManager.default.fileExists(atPath: a.url.path))

        store.purgeAll()
        #expect(!FileManager.default.fileExists(atPath: a.url.path))

        // Blocking file at directory path simulates an unwritable directory failure.
        let blockingFile = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-blocker-\(UUID().uuidString)")
        try Data("block".utf8).write(to: blockingFile)
        defer { try? FileManager.default.removeItem(at: blockingFile) }
        let failingStore = AudioPromptStore(directory: blockingFile)
        do {
            _ = try failingStore.save(samples: syntheticSpeech(seconds: 0.1), durationSeconds: 0.1, mode: .audioOnly, saveHistory: true)
            Issue.record("Expected writeFailed error")
        } catch let error as AudioPromptError {
            if case .writeFailed = error { } else { Issue.record("Unexpected error: \(error)") }
        }
    }

    @Test func historyOnEnforcesMaxFileCapAndClearHistoryPurgesTempAudio() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-cap-\(UUID().uuidString)")
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: dbURL)
        }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = AudioPromptStore.Policy()
        policy.maxFilesWhenHistoryOn = 2
        let store = AudioPromptStore(directory: dir, policy: policy, now: { now })

        let p1 = try store.save(samples: syntheticSpeech(seconds: 0.1), durationSeconds: 0.1, mode: .audioOnly, saveHistory: true)
        now = now.addingTimeInterval(2)
        let p2 = try store.save(samples: syntheticSpeech(seconds: 0.1), durationSeconds: 0.1, mode: .audioOnly, saveHistory: true)
        now = now.addingTimeInterval(2)
        let p3 = try store.save(samples: syntheticSpeech(seconds: 0.1), durationSeconds: 0.1, mode: .audioOnly, saveHistory: true)

        // Oldest file (p1) pruned when cap of 2 is exceeded; p2 and p3 remain.
        #expect(!FileManager.default.fileExists(atPath: p1.url.path))
        #expect(FileManager.default.fileExists(atPath: p2.url.path))
        #expect(FileManager.default.fileExists(atPath: p3.url.path))

        // Clearing HistoryStore invokes onClear and wipes all temp audio prompts.
        let remainingAfterClear = await MainActor.run { () -> Int in
            let history = HistoryStore(url: dbURL, recordingsDirectory: dbURL.appendingPathExtension("recordings"))
            history.onClear = { store.purgeAll() }
            history.clear()
            return (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? -1
        }
        #expect(remainingAfterClear == 0)
        #expect(store.activePrompt() == nil)
    }

    // MARK: - Explicit handoff & clipboard safety (isolated pasteboard only)

    @Test func fileHandoffCopiesFileURLWithoutPlainTextPathAndProtectsClipboardWhenMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AudioPromptStore(directory: dir)
        let prompt = try store.save(samples: syntheticSpeech(seconds: 0.2), durationSeconds: 0.2, mode: .audioOnly, saveHistory: true)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("user clipboard text", forType: .string)

        // Explicit copy puts a native file URL on the pasteboard, NOT a plain text path string.
        let copied = AudioPromptHandoff.copyFileToPasteboard(prompt.url, pasteboard: pb)
        #expect(copied == .copiedFile(prompt.url))
        let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL]
        #expect(urls?.map(\.standardizedFileURL) == [prompt.url.standardizedFileURL])
        #expect(pb.string(forType: .string) == nil)

        // Reveal in Finder invokes revealer only when file exists.
        var revealed: [URL] = []
        let revealResult = AudioPromptHandoff.revealInFinder(prompt.url) { revealed = $0 }
        #expect(revealResult == .revealedInFinder(prompt.url))
        #expect(revealed == [prompt.url])
        #expect(AudioPromptHandoff.dragItemProvider(for: prompt.url) != nil)

        // Once file is gone, copy must NOT clobber the user's clipboard.
        pb.clearContents()
        pb.setString("preserve me", forType: .string)
        store.discardLatest()

        let missingCopy = AudioPromptHandoff.copyFileToPasteboard(prompt.url, pasteboard: pb)
        #expect(missingCopy == .unavailable("Audio prompt expired or missing"))
        #expect(pb.string(forType: .string) == "preserve me")

        var missingRevealed: [URL] = []
        let missingReveal = AudioPromptHandoff.revealInFinder(prompt.url) { missingRevealed = $0 }
        #expect(missingReveal == .unavailable("Audio prompt expired or missing"))
        #expect(missingRevealed.isEmpty)
        #expect(AudioPromptHandoff.dragItemProvider(for: prompt.url) == nil)
    }

    @Test func inserterRestoresClipboardUnlessExplicitAudioCopyChangedIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-prompt-pb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AudioPromptStore(directory: dir)
        let prompt = try store.save(samples: syntheticSpeech(seconds: 0.2), durationSeconds: 0.2, mode: .hybrid, saveHistory: true)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // Case 1: Normal transcript paste restores original clipboard.
        pb.clearContents()
        pb.setString("original clipboard", forType: .string)
        let saved1 = Inserter.snapshot(pb)
        pb.clearContents()
        pb.setString("dictated text", forType: .string)
        let change1 = pb.changeCount
        #expect(Inserter.restore(saved1, to: pb, ifChangeCountIs: change1))
        #expect(pb.string(forType: .string) == "original clipboard")

        // Case 2: Hybrid mode where user explicitly copies WAV before restore fires:
        // restore must NOT clobber the copied WAV file.
        pb.clearContents()
        pb.setString("original clipboard", forType: .string)
        let saved2 = Inserter.snapshot(pb)
        pb.clearContents()
        pb.setString("hybrid transcript", forType: .string)
        let change2 = pb.changeCount

        _ = AudioPromptHandoff.copyFileToPasteboard(prompt.url, pasteboard: pb)
        #expect(!Inserter.restore(saved2, to: pb, ifChangeCountIs: change2))
        let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL]
        #expect(urls?.map(\.standardizedFileURL) == [prompt.url.standardizedFileURL])

        // Case 3: Hybrid auto-copy via finishPaste replaces pasted transcript with native WAV file URL
        // once the target app has read the transcript (if clipboard wasn't changed externally).
        pb.clearContents()
        pb.setString("original clipboard", forType: .string)
        let saved3 = Inserter.snapshot(pb)
        pb.clearContents()
        pb.setString("hybrid transcript", forType: .string)
        let change3 = pb.changeCount
        let autoCopied = Inserter.finishPaste(saved: saved3, to: pb, ifChangeCountIs: change3) {
            if case .copiedFile = AudioPromptHandoff.copyFileToPasteboard(prompt.url, pasteboard: pb) {
                return true
            }
            return false
        }
        #expect(autoCopied)
        let autoUrls = pb.readObjects(forClasses: [NSURL.self]) as? [URL]
        #expect(autoUrls?.map(\.standardizedFileURL) == [prompt.url.standardizedFileURL])
        #expect(pb.string(forType: .string) == nil)

        // Case 4: If the WAV was discarded before finishPaste fires, fall back to restoring original clipboard.
        pb.clearContents()
        pb.setString("original clipboard", forType: .string)
        let saved4 = Inserter.snapshot(pb)
        pb.clearContents()
        pb.setString("hybrid transcript", forType: .string)
        let change4 = pb.changeCount
        store.discardLatest()
        let fellBack = Inserter.finishPaste(saved: saved4, to: pb, ifChangeCountIs: change4) {
            if case .copiedFile = AudioPromptHandoff.copyFileToPasteboard(prompt.url, pasteboard: pb) {
                return true
            }
            return false
        }
        #expect(fellBack)
        #expect(pb.string(forType: .string) == "original clipboard")
    }

    // MARK: - Hotkey Fn / double-Fn / external hands-free regression tests

    @Test func hotkeyPreservesFnHoldDoubleFnAndSupportsExternalHandsFree() {
        var events: [Hotkey.Event] = []
        let hotkey = Hotkey { events.append($0) }

        // Hold Fn >= 0.3s -> start(nil), finish
        hotkey.handleFn(down: true, now: 10.0)
        hotkey.handleFn(down: false, now: 10.5)
        #expect(events == [.start(modeOverride: nil), .finish])
        events.removeAll()

        // Double-tap Fn -> start(nil), handsFree, tap Fn -> finish
        hotkey.handleFn(down: true, now: 20.0)
        hotkey.handleFn(down: false, now: 20.1)
        hotkey.handleFn(down: true, now: 20.2)
        hotkey.handleFn(down: false, now: 20.3)
        hotkey.handleFn(down: true, now: 22.0)
        hotkey.handleFn(down: false, now: 22.1)
        #expect(events == [.start(modeOverride: nil), .handsFree, .finish])
        events.removeAll()

        // Quick tap timeout -> start(nil), cancel
        hotkey.handleFn(down: true, now: 30.0)
        hotkey.handleFn(down: false, now: 30.1)
        hotkey.handleDoubleTapTimeout()
        #expect(events == [.start(modeOverride: nil), .cancel])
        events.removeAll()

        // Fn chord -> start(nil), cancel
        hotkey.handleFn(down: true, now: 40.0)
        hotkey.handleKeyDown(keyCode: 123, now: 40.1) // left arrow
        hotkey.handleFn(down: false, now: 40.2)
        #expect(events == [.start(modeOverride: nil), .cancel])
        events.removeAll()

        // External hands-free (started by menu): typing does not cancel, Esc cancels
        hotkey.beginExternalHandsFree()
        hotkey.handleKeyDown(keyCode: 0, now: 50.0) // 'a'
        #expect(events.isEmpty)
        hotkey.handleKeyDown(keyCode: 53, now: 50.2) // Esc
        #expect(events == [.cancel])
        events.removeAll()

        // External hands-free: tapping Fn finishes (does not start an overlapping take)
        hotkey.beginExternalHandsFree()
        hotkey.handleFn(down: true, now: 60.0)
        hotkey.handleFn(down: false, now: 60.1)
        #expect(events == [.finish])
    }

    @Test func hotkeySupportsOptionFnAudioAndControlFnHybridIncludingNearSimultaneousPress() async {
        var events: [Hotkey.Event] = []
        let hotkey = Hotkey { events.append($0) }

        // Option + Fn hold -> audioOnly
        hotkey.handleFn(down: true, flags: [.maskSecondaryFn, .maskAlternate], now: 10.0)
        hotkey.handleFn(down: false, flags: [.maskAlternate], now: 10.5)
        #expect(events == [.start(modeOverride: .audioOnly), .finish])
        events.removeAll()

        // Control + Fn double-tap -> hybrid hands-free, tap Fn -> finish
        hotkey.handleFn(down: true, flags: [.maskSecondaryFn, .maskControl], now: 20.0)
        hotkey.handleFn(down: false, flags: [.maskControl], now: 20.1)
        hotkey.handleFn(down: true, flags: [.maskSecondaryFn], now: 20.2)
        hotkey.handleFn(down: false, flags: [], now: 20.3)
        hotkey.handleFn(down: true, flags: [.maskSecondaryFn], now: 22.0)
        hotkey.handleFn(down: false, flags: [], now: 22.1)
        #expect(events == [.start(modeOverride: .hybrid), .handsFree, .finish])
        events.removeAll()

        // Near-simultaneous press: Fn lands 50 ms before Option -> upgrades within grace window
        hotkey.handleFn(down: true, flags: [.maskSecondaryFn], now: 30.0)
        hotkey.handleModifierFlags([.maskSecondaryFn, .maskAlternate], now: 30.05)
        // Late modifier change after grace window is ignored
        hotkey.handleModifierFlags([.maskSecondaryFn, .maskControl], now: 30.4)
        hotkey.handleFn(down: false, flags: [], now: 30.6)
        #expect(events == [.start(modeOverride: nil), .upgradeMode(.audioOnly), .finish])
        events.removeAll()

        // Option + Fn + Delete chord still cancels cleanly
        hotkey.handleFn(down: true, flags: [.maskSecondaryFn, .maskAlternate], now: 40.0)
        hotkey.handleKeyDown(keyCode: 51, now: 40.08) // delete
        hotkey.handleFn(down: false, flags: [.maskAlternate], now: 40.15)
        #expect(events == [.start(modeOverride: .audioOnly), .cancel])
        events.removeAll()

        // Command + Option + Fn does not trigger audio mode override
        #expect(Hotkey.modeOverride(for: [.maskCommand, .maskAlternate]) == nil)
        #expect(Hotkey.modeOverride(for: [.maskCommand, .maskControl]) == nil)

        // Dictation.upgradeMode turns a just-started transcript take into audioOnly and captures audio
        let capture = FakeAudioCapture(preRoll: [Float](repeating: 0, count: 1_600))
        let rules = TextRules(dictionaryURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).json"))
        let dictation = Dictation(
            audio: capture, transcriber: Transcriber(), cleaner: Cleaner(), rules: rules,
            cleanupEnabled: false, keepAudio: false, mode: .transcript
        )
        dictation.upgradeMode(to: .audioOnly)
        capture.append(syntheticSpeech(seconds: 0.4))
        dictation.stopRecording()
        #expect(dictation.mode == .audioOnly)
        #expect(dictation.hasDetectedSpeech)
        #expect(!dictation.takeAudio.isEmpty)
        #expect(await dictation.finish().isEmpty)
    }
}
