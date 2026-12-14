import AppKit
import CoreGraphics

/// Watches the Fn/Globe key with a listen-only event tap.
///
/// - Hold Fn: push-to-talk; recording starts on key-down.
/// - Hold Option+Fn / Control+Fn: audio-only / hybrid prompt modes (when opted in).
/// - Double-tap Fn (or Option+Fn / Control+Fn): hands-free; tap Fn again to finish.
/// - A quick single tap, or Fn used as a chord with another key, cancels.
/// - Escape cancels an active dictation.
final class Hotkey {
    enum Event: Equatable {
        case start(modeOverride: PromptMode? = nil)
        case upgradeMode(PromptMode)
        case handsFree
        case finish
        case cancel
        case permissionMissing
    }

    private let fnKeyCode: Int64 = 63
    private let escapeKeyCode: Int64 = 53
    /// Releases shorter than this are taps rather than push-to-talk holds.
    private let tapThreshold: Double = 0.30
    /// A second press within this window after a tap enters hands-free mode.
    private let doubleTapWindow: Double = 0.40
    /// Grace window for pressing Option/Control slightly after Fn when starting a combo.
    private let modifierGraceWindow: Double = 0.20

    private let handler: (Event) -> Void
    private var tap: CFMachPort?

    private enum State {
        case idle
        case holding(since: Double, modeLocked: Bool)
        case awaitingSecondTap(Double)
        case handsFree
        case externalHandsFree
    }
    private var state: State = .idle
    private var fnDown = false
    private var tapTimer: Timer?

    init(handler: @escaping (Event) -> Void) {
        self.handler = handler
    }

    /// Returns false when Input Monitoring permission is missing.
    @discardableResult
    func install() -> Bool {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<Hotkey>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                Log.info("hotkey: tap re-enabled after \(type.rawValue)")
                // Without Input Monitoring the tap is created but keeps getting disabled.
                if !CGPreflightListenEventAccess() { me.handler(.permissionMissing) }
            } else {
                me.handle(type: type, event: event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(mask), callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            Log.info("hotkey: could not create event tap (Input Monitoring permission?)")
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.info("hotkey: event tap installed")
        return true
    }

    /// Called by the app when a dictation ends for reasons other than Fn (e.g. error or shortcut stop).
    func reset() {
        tapTimer?.invalidate()
        state = .idle
    }

    /// Tracks an active take started outside Fn (e.g. an opt-in audio prompt shortcut or menu item),
    /// so Esc cancels it and tapping Fn finishes it instead of starting a second overlapping take.
    func beginExternalHandsFree() {
        guard isIdle else { return }
        tapTimer?.invalidate()
        state = .externalHandsFree
    }

    private func handle(type: CGEventType, event: CGEvent) {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let now = ProcessInfo.processInfo.systemUptime

        if type == .keyDown {
            handleKeyDown(keyCode: keyCode, now: now)
            return
        }

        guard type == .flagsChanged else { return }
        if keyCode == fnKeyCode {
            handleFn(down: event.flags.contains(.maskSecondaryFn), flags: event.flags, now: now)
        } else {
            handleModifierFlags(event.flags, now: now)
        }
    }

    func handleKeyDown(keyCode: Int64, now: Double) {
        if keyCode == escapeKeyCode, !isIdle {
            cancel()
        } else if case .holding(let since, _) = state, now - since < 1.0 {
            // Fn used as a modifier (Fn+arrow, Fn+Delete, Fn+F-key...), not a dictation.
            cancel()
        }
    }

    func handleModifierFlags(_ flags: CGEventFlags, now: Double) {
        guard fnDown, case .holding(let since, let modeLocked) = state, !modeLocked,
              now - since <= modifierGraceWindow,
              let mode = Self.modeOverride(for: flags) else { return }
        state = .holding(since: since, modeLocked: true)
        handler(.upgradeMode(mode))
    }

    func handleFn(down: Bool, flags: CGEventFlags = [], now: Double) {
        guard down != fnDown else { return }
        fnDown = down

        switch (state, down) {
        case (.idle, true):
            let override = Self.modeOverride(for: flags)
            state = .holding(since: now, modeLocked: override != nil)
            handler(.start(modeOverride: override))
        case (.holding(let since, _), false):
            if now - since >= tapThreshold {
                state = .idle
                handler(.finish)
            } else {
                state = .awaitingSecondTap(now)
                tapTimer?.invalidate()
                tapTimer = Timer.scheduledTimer(withTimeInterval: doubleTapWindow, repeats: false) { [weak self] _ in
                    guard let self, case .awaitingSecondTap = self.state else { return }
                    self.cancel()
                }
            }
        case (.awaitingSecondTap, true):
            tapTimer?.invalidate()
            state = .handsFree
            Log.info("hotkey: hands-free mode")
            handler(.handsFree)
        case (.handsFree, true), (.externalHandsFree, true):
            state = .idle
            handler(.finish)
        default:
            break
        }
    }

    static func modeOverride(for flags: CGEventFlags) -> PromptMode? {
        guard !flags.contains(.maskCommand) else { return nil }
        if flags.contains(.maskAlternate) { return .audioOnly }
        if flags.contains(.maskControl) { return .hybrid }
        return nil
    }

    func handleDoubleTapTimeout() {
        guard case .awaitingSecondTap = state else { return }
        cancel()
    }

    private var isIdle: Bool {
        if case .idle = state { return true }
        return false
    }

    private func cancel() {
        tapTimer?.invalidate()
        state = .idle
        handler(.cancel)
    }
}
