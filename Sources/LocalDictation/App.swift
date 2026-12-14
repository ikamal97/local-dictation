import AppKit
import AVFoundation
import Carbon
import ApplicationServices
import Combine
import FluidAudio

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = AppModel()
    private let audio = AudioCapture()
    private let transcriber = Transcriber()
    private let cleaner = Cleaner()
    private let audioPrompts = AudioPromptStore()
    private lazy var rules = TextRules(dictionaryURL: Paths.dictionary)
    private lazy var window = MainWindowController(model: model)
    private var hotkey: Hotkey!

    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: "Loading models…", action: nil, keyEquivalent: "")
    private let audioPromptMenu = NSMenu(title: "Audio Prompts")
    private lazy var overlay: Overlay = Overlay(
        levelSource: { [audio] in audio.level },
        onCopyAudioFile: { [weak self] in self?.copyLastAudioFile() },
        onRevealAudioFile: { [weak self] in self?.revealLastAudioFile() },
        onDismissAudioReady: { [weak self] in self?.overlay.dismissAudioReadyIfVisible() }
    )
    private var warnedAboutPermission = false
    private let shortcuts = Shortcuts()
    private var audioPromptShortcutRegistrations: [Shortcuts.Registration] = []
    private var audioPromptExpiryTimer: Timer?
    private lazy var lastTranscript = (try? String(contentsOf: Paths.lastTranscript, encoding: .utf8)) ?? ""
    private let startSound = NSSound(named: "Tink")
    private var observers: Set<AnyCancellable> = []
    private lazy var corrections = CorrectionWatcher { [weak self] learned in self?.learn(learned) }

    private var current: Dictation?
    private weak var latestTake: Dictation?

    func applicationWillTerminate(_ notification: Notification) {
        audioPromptExpiryTimer?.invalidate()
        audioPrompts.purgeAll()
        cleaner.shutdown()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Sweep any temporary WAV handoff files left behind by a prior unclean exit.
        audioPrompts.purgeAll()
        wireModelCallbacks()

        setUpMainMenu()
        setUpStatusItem()
        setIcon(.idle)
        _ = overlay // Build the hosting view before the first shortcut.
        startSound?.volume = 0.3

        audio.preferredDeviceUID = model.inputDeviceUID.isEmpty ? nil : model.inputDeviceUID
        model.$inputDeviceUID.dropFirst().sink { [audio] uid in
            audio.preferredDeviceUID = uid.isEmpty ? nil : uid
        }.store(in: &observers)

        model.$audioPromptEnabled.combineLatest(model.$audioPromptShortcutsEnabled)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                self?.syncAudioPromptShortcuts()
            }.store(in: &observers)

        model.$saveHistory.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] saveHistory in
                guard let self else { return }
                self.audioPrompts.prune(saveHistory: saveHistory)
                self.refreshActiveAudioPrompt()
            }.store(in: &observers)

        audioPromptExpiryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.audioPrompts.prune(saveHistory: self.model.saveHistory)
                self.refreshActiveAudioPrompt()
            }
        }

        if audio.hasDemoAudio {
            model.isAudioReady = true
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard granted else {
                    if !self.audio.hasDemoAudio {
                        self.setStatus("Microphone access denied — enable it in System Settings")
                    }
                    return
                }
                do {
                    try self.audio.start()
                    self.model.isAudioReady = true
                } catch {
                    if !self.audio.hasDemoAudio {
                        self.setStatus("Microphone error: \(error.localizedDescription)")
                    }
                }
            }
        }

        hotkey = Hotkey { [weak self] event in self?.handle(event) }
        // Same bindings Wispr Flow uses.
        shortcuts.register(keyCode: kVK_ANSI_V, modifiers: controlKey | cmdKey) { [weak self] in self?.pasteLast() }
        shortcuts.register(keyCode: kVK_ANSI_C, modifiers: controlKey | cmdKey) { [weak self] in self?.copyLast() }
        syncAudioPromptShortcuts()

        if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
        if !hotkey.install() || !CGPreflightListenEventAccess() {
            setStatus("Allow Input Monitoring for LocalDictation, then relaunch")
            overlay.show(.message("Allow Input Monitoring in System Settings"))
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            Log.info("app: Accessibility permission not granted yet (needed to paste)")
        }

        Task.detached(priority: .userInitiated) { [transcriber, cleaner] in
            do {
                try await transcriber.load(version: .v3)
                await MainActor.run {
                    self.model.isReady = true
                    self.setStatus("Ready — hold fn to dictate")
                }
            } catch {
                await MainActor.run { self.setStatus("Speech model failed: \(error.localizedDescription)") }
            }
            if FileManager.default.fileExists(atPath: Paths.cleanupModel.path) {
                do { try cleaner.load(path: Paths.cleanupModel) } catch { Log.info("cleanup: \(error)") }
            } else {
                Log.info("cleanup: no model at \(Paths.cleanupModel.path); using rules only")
            }
        }
    }

    /// Opening the app again from Spotlight or the Dock shows the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.show()
        return true
    }

    private func wireModelCallbacks() {
        model.onCopyAudioPrompt = { [weak self] in self?.copyLastAudioFile() }
        model.onRevealAudioPrompt = { [weak self] in self?.revealLastAudioFile() }
        model.onDiscardAudioPrompt = { [weak self] in self?.discardLastAudioFile() }
        model.history.onClear = { [weak self] in
            guard let self else { return }
            self.audioPrompts.purgeAll()
            self.model.activeAudioPrompt = nil
            self.overlay.dismissAudioReadyIfVisible()
        }
    }

    private func syncAudioPromptShortcuts() {
        for reg in audioPromptShortcutRegistrations {
            shortcuts.unregister(reg)
        }
        audioPromptShortcutRegistrations.removeAll()
        model.audioPromptShortcutConflicts = []

        guard model.audioPromptEnabled, model.audioPromptShortcutsEnabled else { return }

        let mods = controlKey | cmdKey
        let bindings: [(label: String, keyCode: Int, action: () -> Void)] = [
            ("⌃⌘A", kVK_ANSI_A, { [weak self] in self?.copyLastAudioFile() }),
            ("⌃⌘R", kVK_ANSI_R, { [weak self] in self?.revealLastAudioFile() }),
        ]

        var conflicts: [String] = []
        for binding in bindings {
            if let reg = shortcuts.register(keyCode: binding.keyCode, modifiers: mods, action: binding.action) {
                audioPromptShortcutRegistrations.append(reg)
            } else {
                conflicts.append(binding.label)
            }
        }
        model.audioPromptShortcutConflicts = conflicts
        if !conflicts.isEmpty {
            Log.info("shortcuts: audio prompt shortcut conflicts: \(conflicts.joined(separator: ", "))")
        }
    }

    private func refreshActiveAudioPrompt() {
        let active = audioPrompts.activePrompt()
        model.activeAudioPrompt = active
        if active == nil {
            overlay.dismissAudioReadyIfVisible()
        }
    }

    // MARK: - Dictation flow

    private func handle(_ event: Hotkey.Event) {
        switch event {
        case .start(let modeOverride):
            let mode = model.audioPromptEnabled ? (modeOverride ?? model.effectiveFnMode) : .transcript
            startTake(mode: mode, handsFree: false, triggeredByHotkey: true)
        case .upgradeMode(let newMode):
            guard model.audioPromptEnabled, let dictation = current, dictation.mode == .transcript else { return }
            dictation.upgradeMode(to: newMode)
            overlay.show(.recording(handsFree: false, mode: newMode))
            Log.info("dictation: upgraded take mode to \(newMode.rawValue)")
        case .handsFree:
            guard let dictation = current else { return }
            overlay.show(.recording(handsFree: true, mode: dictation.mode))
        case .permissionMissing:
            guard !warnedAboutPermission else { return }
            warnedAboutPermission = true
            setStatus("Allow Input Monitoring for LocalDictation, then relaunch")
            overlay.show(.message("Allow Input Monitoring in System Settings"))
        case .cancel:
            cancelCurrentTake()
        case .finish:
            finishCurrentTake()
        }
    }

    private func toggleAudioPrompt(mode: PromptMode) {
        guard model.audioPromptEnabled else { return }
        if let dictation = current {
            guard dictation.mode == mode else { return }
            hotkey.reset()
            finishCurrentTake()
        } else if startTake(mode: mode, handsFree: true, triggeredByHotkey: false) {
            hotkey.beginExternalHandsFree()
        }
    }

    @discardableResult
    private func startTake(mode: PromptMode, handsFree: Bool, triggeredByHotkey: Bool) -> Bool {
        guard current == nil else { return false }
        if mode.transcribesText {
            guard model.isReady else {
                if mode == .hybrid { overlay.notice(.message("Speech model still loading")) }
                return false
            }
        } else {
            guard model.isAudioReady else {
                overlay.notice(.message("Microphone is not ready"))
                return false
            }
        }

        let keyDownAt = nowMs()
        corrections.stop()
        let keepRecording = model.saveHistory && model.saveAudio
        let dictation = Dictation(
            audio: audio,
            transcriber: transcriber,
            cleaner: cleaner,
            rules: rules,
            cleanupEnabled: model.cleanupEnabled,
            keepAudio: keepRecording,
            mode: mode
        )
        current = dictation
        latestTake = dictation
        overlay.show(.recording(handsFree: handsFree, mode: mode))

        if mode.transcribesText {
            if model.cleanupEnabled { cleaner.prepareForTake() }
            rules.reloadIfChanged()
            DispatchQueue.global(qos: .userInitiated).async {
                let ctx = ContextCapture.capture()
                DispatchQueue.main.async { dictation.context = ctx }
            }
        }

        let sourceLabel = triggeredByHotkey ? "fn" : "opt-in"
        Log.info("dictation: start (\(mode.rawValue), \(sourceLabel), key-down to recording \(String(format: "%.1f", nowMs() - keyDownAt)) ms)")
        setIcon(.recording)
        if model.startSound {
            startSound?.stop()
            startSound?.play()
        }
        return true
    }

    private func cancelCurrentTake() {
        guard let dictation = current else { return }
        dictation.cancel()
        current = nil
        overlay.show(.cancelled)
        setIcon(.idle)
        Log.info("dictation: cancelled (\(dictation.mode.rawValue))")
    }

    private func finishCurrentTake() {
        guard let dictation = current else { return }
        let releasedAt = nowMs()
        dictation.stopRecording()
        current = nil
        setIcon(.processing)
        overlay.show(.processing(label: dictation.mode.processingLabel))

        Task { @MainActor in
            let transcript = await dictation.finish()
            let text = dictation.mode.transcribesText ? self.rules.fit(transcript, to: dictation.context) : ""
            let isLatest = self.latestTake === dictation
            let latency = Int(nowMs() - releasedAt)
            let plan = PromptCompletionPlan.evaluate(
                mode: dictation.mode,
                noAudio: dictation.noAudio,
                hasDetectedSpeech: dictation.hasDetectedSpeech,
                fittedText: text,
                hasAudioSamples: !dictation.takeAudio.isEmpty,
                saveHistory: self.model.saveHistory,
                saveAudio: self.model.saveAudio
            )

            switch plan {
            case .noAudio:
                if isLatest { self.overlay.show(.message("No audio from the microphone")) }
            case .noSpeech:
                if isLatest { self.overlay.show(.message("Didn't catch that")) }
            case .deliver(let insertText, let saveAudioPrompt, let recordHistory, let recordTestingAudio):
                var savedPrompt: AudioPrompt?
                var audioSaveFailed = false
                if saveAudioPrompt {
                    do {
                        let prompt = try self.audioPrompts.save(
                            samples: dictation.takeAudio,
                            sampleRate: Int(AudioCapture.sampleRate),
                            durationSeconds: dictation.audioSeconds,
                            mode: dictation.mode,
                            transcript: insertText ? transcript : nil,
                            saveHistory: self.model.saveHistory
                        )
                        savedPrompt = prompt
                        self.model.activeAudioPrompt = prompt
                        Log.info("audio-prompt: saved \(prompt.url.lastPathComponent) (\(prompt.byteCount) bytes, mode \(dictation.mode.rawValue))")
                    } catch {
                        audioSaveFailed = true
                        Log.info("audio-prompt: save failed: \(error.localizedDescription)")
                    }
                }

                let shouldAutoCopy = self.model.autoCopyAudioPrompt && savedPrompt != nil

                if insertText {
                    let afterPaste: (() -> Bool)? = shouldAutoCopy ? { [audioPrompts = self.audioPrompts] in
                        guard let prompt = savedPrompt,
                              audioPrompts.activePrompt()?.id == prompt.id else { return false }
                        if case .copiedFile = AudioPromptHandoff.copyFileToPasteboard(prompt.url) {
                            Log.info("audio-prompt: auto-copied file URL after hybrid paste (\(prompt.url.lastPathComponent))")
                            return true
                        }
                        return false
                    } : nil
                    Inserter.insert(text, afterPaste: afterPaste)
                    if isLatest && self.model.learnCorrections { self.corrections.watch(text) }
                    self.remember(transcript)
                }

                if recordHistory {
                    let appName = HistoryStore.appName(forBundleID: dictation.context.bundleID)
                    let id = self.model.history.add(
                        text: transcript, appName: appName, audioSeconds: dictation.audioSeconds, latencyMs: latency)
                    if recordTestingAudio, let id, !dictation.takeAudio.isEmpty {
                        let record = TakeRecord(
                            id: id, date: Date(), sampleRate: Int(AudioCapture.sampleRate), audioSeconds: dictation.audioSeconds,
                            cleanupEnabled: self.model.cleanupEnabled, segments: dictation.segments, finalText: transcript,
                            pastedText: text, appName: appName, latencyMs: latency)
                        self.model.history.recordings.save(record, samples: dictation.takeAudio)
                    }
                }

                if let prompt = savedPrompt {
                    var autoCopiedNow = false
                    if shouldAutoCopy && !insertText {
                        if case .copiedFile = AudioPromptHandoff.copyFileToPasteboard(prompt.url) {
                            autoCopiedNow = true
                            Log.info("audio-prompt: auto-copied file URL (\(prompt.url.lastPathComponent))")
                        }
                    }
                    if isLatest {
                        let summary: String
                        if insertText {
                            summary = shouldAutoCopy
                                ? "Inserted · WAV copied (\(prompt.formattedDuration))"
                                : "Inserted · WAV ready (\(prompt.formattedDuration))"
                        } else if dictation.mode == .hybrid {
                            summary = autoCopiedNow
                                ? "WAV copied (\(prompt.formattedDuration)) · no transcript"
                                : "WAV ready (\(prompt.formattedDuration)) · no transcript"
                        } else {
                            summary = autoCopiedNow
                                ? "WAV copied (\(prompt.formattedDuration)) · ⌘V"
                                : "Audio WAV ready (\(prompt.formattedDuration))"
                        }
                        self.overlay.show(.audioReady(.init(prompt: prompt, summary: summary)))
                    }
                } else if audioSaveFailed {
                    if isLatest {
                        let message = insertText ? "Inserted text, couldn't save WAV" : "Could not save audio WAV"
                        self.overlay.show(.message(message))
                    }
                } else if isLatest {
                    self.overlay.show(.done("Inserted"))
                }
            }

            if isLatest { self.setIcon(.idle) }
            Log.info("dictation: done (\(dictation.mode.rawValue)), release to finish \(latency) ms, \(text.split(separator: " ").count) words")
        }
    }

    // MARK: - Audio prompt handoff

    @objc private func recordAudioOnlyFromMenu() {
        toggleAudioPrompt(mode: .audioOnly)
    }

    @objc private func recordHybridFromMenu() {
        toggleAudioPrompt(mode: .hybrid)
    }

    @objc private func copyLastAudioFile() {
        guard let prompt = audioPrompts.activePrompt() else {
            model.activeAudioPrompt = nil
            overlay.notice(.message("No active audio prompt"))
            return
        }
        switch AudioPromptHandoff.copyFileToPasteboard(prompt.url) {
        case .copiedFile:
            overlay.notice(.done("WAV file copied — ⌘V to attach"))
            Log.info("audio-prompt: copied file URL \(prompt.url.lastPathComponent)")
        case .unavailable(let reason):
            refreshActiveAudioPrompt()
            overlay.notice(.message(reason))
        case .revealedInFinder:
            break
        }
    }

    @objc private func revealLastAudioFile() {
        guard let prompt = audioPrompts.activePrompt() else {
            model.activeAudioPrompt = nil
            overlay.notice(.message("No active audio prompt"))
            return
        }
        switch AudioPromptHandoff.revealInFinder(prompt.url) {
        case .revealedInFinder:
            overlay.notice(.done("Revealed WAV in Finder"))
            Log.info("audio-prompt: revealed \(prompt.url.lastPathComponent) in Finder")
        case .unavailable(let reason):
            refreshActiveAudioPrompt()
            overlay.notice(.message(reason))
        case .copiedFile:
            break
        }
    }

    @objc private func discardLastAudioFile() {
        guard audioPrompts.activePrompt() != nil else {
            model.activeAudioPrompt = nil
            overlay.notice(.message("No active audio prompt"))
            return
        }
        audioPrompts.discardLatest()
        model.activeAudioPrompt = nil
        overlay.dismissAudioReadyIfVisible()
        overlay.notice(.done("Discarded audio prompt"))
        Log.info("audio-prompt: discarded latest WAV")
    }

    @objc private func selectDefaultPromptMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = PromptMode(rawValue: raw) else { return }
        model.defaultPromptMode = mode
    }

    // MARK: - Learning from corrections

    private func learn(_ learned: [Corrections.Correction]) {
        for c in learned {
            model.dictionary.learn(from: c.from, to: c.to)
            Log.info("dictionary: learned \"\(c.from)\" → \"\(c.to)\"")
        }
        let names = learned.map { "“\($0.to)”" }.joined(separator: ", ")
        overlay.notice(.learned("Added \(names) to dictionary"))
    }

    // MARK: - Last transcript

    private func remember(_ transcript: String) {
        lastTranscript = transcript
        try? Data(transcript.utf8).write(to: Paths.lastTranscript, options: .atomic)
    }

    @objc private func pasteLast() {
        guard !lastTranscript.isEmpty else { return overlay.notice(.message("No transcript yet")) }
        let transcript = lastTranscript
        corrections.stop()
        DispatchQueue.global(qos: .userInitiated).async {
            // The shortcut fires on key-down, with ⌃⌘ still held. A ⌘V posted now reaches the app
            // as ⌃⌘V, which isn't Paste, so wait (up to 2 s) for the modifiers to come up.
            let held: CGEventFlags = [.maskControl, .maskCommand, .maskAlternate, .maskShift]
            let deadline = Date().addingTimeInterval(2)
            while !CGEventSource.flagsState(.hidSystemState).intersection(held).isEmpty, Date() < deadline {
                usleep(10_000)
            }
            let ctx = ContextCapture.capture()
            DispatchQueue.main.async {
                Inserter.insert(self.rules.fit(transcript, to: ctx))
                self.overlay.notice(.done("Pasted last transcript"))
                Log.info("paste-last: pasted \(transcript.split(separator: " ").count) words")
            }
        }
    }

    @objc private func copyLast() {
        guard !lastTranscript.isEmpty else { return overlay.notice(.message("No transcript yet")) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastTranscript, forType: .string)
        overlay.notice(.done("Copied last transcript"))
    }

    // MARK: - Menus

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(item("Open Local Dictation", #selector(openWindow), key: ""))
        menu.addItem(item("History", #selector(openHistory), key: ""))
        menu.addItem(.separator())
        menu.addItem(item("Paste Last Transcript", #selector(pasteLast), key: "v", modifiers: [.control, .command]))
        menu.addItem(item("Copy Last Transcript", #selector(copyLast), key: "c", modifiers: [.control, .command]))
        audioPromptMenu.delegate = self
        audioPromptMenu.autoenablesItems = false
        menu.addItem(submenu(audioPromptMenu, title: "Audio Prompts"))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(NSMenuItem(title: "Quit Local Dictation", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === audioPromptMenu else { return }
        rebuildAudioPromptMenu()
    }

    private func rebuildAudioPromptMenu() {
        audioPromptMenu.removeAllItems()
        guard model.audioPromptEnabled else {
            audioPromptMenu.addItem(item("Enable Audio Prompt Modes…", #selector(openSettings), key: ""))
            return
        }

        let shortcutModifiers: NSEvent.ModifierFlags = [.control, .command]
        let showKeys = model.audioPromptShortcutsEnabled

        let audioRecording = current?.mode == .audioOnly
        let audioItem = item(
            audioRecording ? "Stop Audio-Only Prompt" : "Record Audio-Only Prompt (⌥+fn)",
            #selector(recordAudioOnlyFromMenu),
            key: "",
            modifiers: []
        )
        audioItem.isEnabled = audioRecording || (current == nil && model.isAudioReady)
        audioPromptMenu.addItem(audioItem)

        let hybridRecording = current?.mode == .hybrid
        let hybridItem = item(
            hybridRecording ? "Stop Hybrid Prompt" : "Record Hybrid Prompt (⌃+fn)",
            #selector(recordHybridFromMenu),
            key: "",
            modifiers: []
        )
        hybridItem.isEnabled = hybridRecording || (current == nil && model.isReady)
        audioPromptMenu.addItem(hybridItem)

        audioPromptMenu.addItem(.separator())

        let active = audioPrompts.activePrompt()
        model.activeAudioPrompt = active
        let hasAudio = active != nil

        let copyItem = item(
            "Copy Last Audio File (WAV)",
            #selector(copyLastAudioFile),
            key: showKeys ? "a" : "",
            modifiers: shortcutModifiers
        )
        copyItem.isEnabled = hasAudio
        audioPromptMenu.addItem(copyItem)

        let revealItem = item(
            "Reveal Last Audio in Finder",
            #selector(revealLastAudioFile),
            key: showKeys ? "r" : "",
            modifiers: shortcutModifiers
        )
        revealItem.isEnabled = hasAudio
        audioPromptMenu.addItem(revealItem)

        let discardItem = item("Discard Last Audio Prompt", #selector(discardLastAudioFile), key: "")
        discardItem.isEnabled = hasAudio
        audioPromptMenu.addItem(discardItem)

        audioPromptMenu.addItem(.separator())

        let modeMenu = NSMenu(title: "Default fn Mode")
        for mode in PromptMode.allCases {
            let modeItem = item(mode.title, #selector(selectDefaultPromptMode(_:)), key: "")
            modeItem.representedObject = mode.rawValue
            modeItem.state = model.defaultPromptMode == mode ? .on : .off
            modeMenu.addItem(modeItem)
        }
        audioPromptMenu.addItem(submenu(modeMenu, title: "Default fn Mode"))
    }

    /// Standard app and Edit menus, so copy/paste/select-all work in the window's text fields.
    private func setUpMainMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(item("Settings…", #selector(openSettings), key: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Hide Local Dictation", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(NSMenuItem(title: "Quit Local Dictation", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(submenu(appMenu, title: "Local Dictation"))

        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        main.addItem(submenu(edit, title: "Edit"))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        main.addItem(submenu(windowMenu, title: "Window"))

        NSApp.mainMenu = main
    }

    private func item(_ title: String, _ action: Selector, key: String, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    private func submenu(_ menu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc private func openWindow() { window.show(.home) }
    @objc private func openHistory() { window.show(.history) }
    @objc private func openSettings() { window.show(.settings) }

    private func setIcon(_ state: MenuBarIcon.State) {
        statusItem.button?.image = MenuBarIcon.image(state)
    }

    private func setStatus(_ text: String) {
        statusLine.title = text
        model.status = text
        Log.info("status: \(text)")
    }
}

@main
enum Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
