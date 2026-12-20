import AppKit
import SwiftUI

/// Floating pill near the bottom of the screen that shows what dictation is doing.
/// It never takes focus or mouse events, so the target app keeps the cursor.
@MainActor
final class Overlay {
    struct AudioReadyNotice: Equatable {
        let prompt: AudioPrompt
        let summary: String
    }

    enum Phase: Equatable {
        case hidden
        case recording(handsFree: Bool, mode: PromptMode = .transcript)
        case processing(label: String = "Transcribing")
        case audioReady(AudioReadyNotice)
        case done(String)
        case learned(String)
        case cancelled
        case message(String)

        var isRecording: Bool { if case .recording = self { true } else { false } }
        var isProcessing: Bool { if case .processing = self { true } else { false } }
        var isAudioReady: Bool { if case .audioReady = self { true } else { false } }
        var isInteractive: Bool { isAudioReady }
    }

    private static let defaultWidth: CGFloat = 340
    private static let audioReadyWidth: CGFloat = 500
    private static let panelHeight: CGFloat = 64

    private let model = OverlayModel()
    private var panel: NSPanel?
    private var levelTimer: Timer?
    private var hideWork: DispatchWorkItem?
    private var checkWork: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private let levelSource: () -> Float
    private var wantsVisible: Bool { model.phase != .hidden }

    init(
        levelSource: @escaping () -> Float,
        onCopyAudioFile: (() -> Void)? = nil,
        onRevealAudioFile: (() -> Void)? = nil,
        onDismissAudioReady: (() -> Void)? = nil
    ) {
        self.levelSource = levelSource
        model.onCopyAudioFile = onCopyAudioFile
        model.onRevealAudioFile = onRevealAudioFile
        model.onDismissAudioReady = onDismissAudioReady

        // Warm SwiftUI hosting once at launch without leaving an ordered-out NSPanel
        // sitting in WindowServer where sleep/wake or display changes can evict it from
        // native full-screen Spaces.
        _ = NSHostingView(rootView: OverlayView(model: model))

        // Space switches (entering or leaving a full-screen app), display changes, and
        // sleep/wake can drop the panel or leave it on the wrong screen; put it back
        // while it is in use.
        let workspace = NSWorkspace.shared.notificationCenter
        let workspaceEvents: [(Notification.Name, Bool)] = [
            (NSWorkspace.activeSpaceDidChangeNotification, false),
            (NSWorkspace.didActivateApplicationNotification, false),
            (NSWorkspace.didWakeNotification, true),
            (NSWorkspace.screensDidWakeNotification, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, true),
        ]
        for (name, forceRebuild) in workspaceEvents {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.reassert(note.name.rawValue, forceRebuild: forceRebuild) }
            }
            workspaceObservers.append(token)
        }
        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reassert("screens changed", forceRebuild: true) }
        }
        appObservers.append(screenToken)
    }

    deinit {
        let workspace = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers { workspace.removeObserver(token) }
        for token in appObservers { NotificationCenter.default.removeObserver(token) }
    }

    /// Clipboard and dictionary notices must never end a live recording or processing UI.
    func notice(_ phase: Phase) {
        guard !model.phase.isRecording, !model.phase.isProcessing else { return }
        show(phase)
    }

    func dismissAudioReadyIfVisible() {
        guard model.phase.isAudioReady else { return }
        show(.hidden)
    }

    func show(_ phase: Phase) {
        hideWork?.cancel()
        checkWork?.cancel()
        let appearing = !wantsVisible
        let previousWidth = panel?.frame.width
        model.phase = phase
        if phase.isRecording { startLevels() } else { stopLevels() }
        guard wantsVisible else {
            tearDownPanel()
            return
        }

        let targetWidth = Self.panelWidth(for: phase)
        let targetScreen = Self.targetScreen()
        let screenChanged = Self.screenChanged(from: panel?.screen, to: targetScreen)
        let needsFreshPanel = panel == nil || appearing || panel?.isOnActiveSpace == false || screenChanged

        if needsFreshPanel {
            rebuildPanel(width: targetWidth, interactive: phase.isInteractive, on: targetScreen)
        } else if let panel {
            panel.ignoresMouseEvents = !phase.isInteractive
            if previousWidth != targetWidth {
                panel.setContentSize(NSSize(width: targetWidth, height: Self.panelHeight))
            }
            if phase.isRecording || previousWidth != targetWidth {
                position(panel, on: targetScreen)
            }
            panel.orderFrontRegardless()
        }
        scheduleCheck()

        let linger: Double? = switch phase {
        case .audioReady: 12.0
        case .done(let text): text.count > 20 ? 1.8 : 0.7
        case .learned: 2.5
        case .cancelled: 0.8
        case .message: 4.0
        default: nil
        }
        if let linger {
            let work = DispatchWorkItem { [weak self] in self?.show(.hidden) }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
        }
    }

    private func reassert(_ reason: String, forceRebuild: Bool = false) {
        guard wantsVisible else { return }
        let targetScreen = Self.targetScreen()
        let screenChanged = Self.screenChanged(from: panel?.screen, to: targetScreen)
        if forceRebuild || panel == nil || panel?.isOnActiveSpace == false || screenChanged {
            rebuildPanel(width: Self.panelWidth(for: model.phase), interactive: model.phase.isInteractive, on: targetScreen)
        } else if let panel {
            position(panel, on: targetScreen)
            panel.orderFrontRegardless()
        }
        scheduleCheck(reason: reason)
    }

    /// Shortly after showing, confirm the window server actually has the pill on screen;
    /// if not, log why and rebuild the panel so WindowServer attaches a fresh window to
    /// the active (including native full-screen) Space.
    private func scheduleCheck(reason: String = "show", attempt: Int = 0) {
        checkWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantsVisible else { return }
            guard let panel = self.panel else {
                self.rebuildPanel(width: Self.panelWidth(for: self.model.phase), interactive: self.model.phase.isInteractive)
                if attempt < 3 { self.scheduleCheck(reason: "retry", attempt: attempt + 1) }
                return
            }
            let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(panel.windowNumber))
                as? [[String: Any]])?.first
            let onScreen = info?[kCGWindowIsOnscreen as String] as? Bool ?? false
            let activeSpace = panel.isOnActiveSpace
            let visible = panel.occlusionState.contains(.visible)
            guard !onScreen || !activeSpace || !visible else { return }
            let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            Log.info("overlay: not on screen after \(reason) (wid \(panel.windowNumber), cgOnscreen \(onScreen), activeSpace \(activeSpace), visible \(visible), frontmost \(app), frame \(panel.frame)); rebuilding")
            self.rebuildPanel(width: Self.panelWidth(for: self.model.phase), interactive: self.model.phase.isInteractive)
            if attempt < 3 { self.scheduleCheck(reason: "retry", attempt: attempt + 1) }
        }
        checkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + [0.10, 0.20, 0.40, 0.80][attempt], execute: work)
    }

    private func rebuildPanel(width: CGFloat, interactive: Bool, on screen: NSScreen? = nil) {
        tearDownPanel()
        let targetScreen = screen ?? Self.targetScreen()
        let frame = targetScreen.map { Self.panelFrame(forVisibleFrame: $0.visibleFrame, width: width) }
            ?? NSRect(x: 0, y: 0, width: width, height: Self.panelHeight)
        let fresh = makePanel(frame: frame, interactive: interactive)
        panel = fresh
        fresh.orderFrontRegardless()
    }

    private func tearDownPanel() {
        guard let existing = panel else { return }
        panel = nil
        existing.contentView = nil
        existing.orderOut(nil)
        existing.close()
    }

    private func makePanel(frame: NSRect, interactive: Bool) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        // Above full-screen apps' toolbar windows (level 26), which sit over .statusBar.
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = !interactive
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: OverlayView(model: model))
        panel.animationBehavior = .none
        return panel
    }

    /// Bottom-center of the screen the user is typing on, just above the Dock.
    private func position(_ panel: NSPanel, on screen: NSScreen? = nil) {
        guard let visible = (screen ?? Self.targetScreen())?.visibleFrame else { return }
        let frame = Self.panelFrame(forVisibleFrame: visible, width: panel.frame.width)
        panel.setFrameOrigin(frame.origin)
    }

    private static func targetScreen() -> NSScreen? {
        let found = NSScreen.screens.count == 1 ? NSScreen.screens.first : frontmostWindowScreen()
        if found == nil {
            Log.info("overlay: no window found for \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"); using mouse screen")
        }
        return found ?? mouseScreen() ?? NSScreen.main
    }

    private static func displayID(of screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private static func screenChanged(from current: NSScreen?, to target: NSScreen?) -> Bool {
        guard let targetID = displayID(of: target) else { return false }
        return displayID(of: current) != targetID
    }

    static func panelWidth(for phase: Phase) -> CGFloat {
        phase.isAudioReady ? audioReadyWidth : defaultWidth
    }

    static func panelFrame(forVisibleFrame visible: NSRect, width: CGFloat) -> NSRect {
        NSRect(
            x: visible.midX - width / 2,
            y: visible.minY + 28,
            width: width,
            height: panelHeight
        )
    }

    /// Exposed for tests inspecting the live panel lifecycle.
    var activePanelForTesting: NSPanel? { panel }

    /// Screen holding the frontmost app's topmost window. The mouse can sit on another
    /// display (common with a full-screen app), so it is only a fallback.
    private static func frontmostWindowScreen() -> NSScreen? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }

        // The list is front-to-back; take the first normal-layer window owned by the app.
        for info in windows {
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width >= 100, bounds.height >= 100
            else { continue }
            if let index = bestScreenIndex(
                forCGWindowBounds: bounds,
                primaryFrame: primary.frame,
                screenFrames: NSScreen.screens.map(\.frame)
            ) {
                return NSScreen.screens[index]
            }
            return nil
        }
        return nil
    }

    static func bestScreenIndex(forCGWindowBounds bounds: CGRect, primaryFrame: NSRect, screenFrames: [NSRect]) -> Int? {
        // CG window bounds are top-left based on the primary display; flip to AppKit.
        let rect = NSRect(
            x: bounds.minX,
            y: primaryFrame.maxY - bounds.maxY,
            width: bounds.width,
            height: bounds.height
        )
        return screenFrames.indices.max { a, b in
            area(screenFrames[a].intersection(rect)) < area(screenFrames[b].intersection(rect))
        }.flatMap { area(screenFrames[$0].intersection(rect)) > 0 ? $0 : nil }
    }

    private static func mouseScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
    }

    private static func area(_ r: NSRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }

    private func startLevels() {
        guard levelTimer == nil else { return }
        model.levels = Array(repeating: 0, count: OverlayModel.barCount)
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let rms = max(self.levelSource(), 1e-6)
                let db = 20 * log10(rms)
                let normalized = CGFloat(min(max((db + 55) / 40, 0), 1))
                var levels = self.model.levels
                levels.removeFirst()
                levels.append(normalized)
                self.model.levels = levels
            }
        }
    }

    private func stopLevels() {
        levelTimer?.invalidate()
        levelTimer = nil
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    static let barCount = 28
    @Published var phase: Overlay.Phase = .hidden
    @Published var levels: [CGFloat] = Array(repeating: 0, count: barCount)
    var onCopyAudioFile: (() -> Void)?
    var onRevealAudioFile: (() -> Void)?
    var onDismissAudioReady: (() -> Void)?
}

private struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        content
            .padding(.horizontal, 16)
            .frame(height: 40)
            .background(
                Capsule()
                    .fill(.black.opacity(0.78))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            )
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .recording(let handsFree, let mode):
            HStack(spacing: 10) {
                if let badge = mode.badgeLabel {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.85), in: Capsule())
                }
                PulsingDot()
                Waveform(levels: model.levels)
                if handsFree {
                    Text("fn to finish")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .transition(.opacity)
                }
            }
        case .processing(let text):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(.white)
                label(text)
            }
        case .audioReady(let notice):
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.indigo)
                    label(notice.summary)
                }
                .help("Drag WAV file into a composer")
                .onDrag {
                    AudioPromptHandoff.dragItemProvider(for: notice.prompt.url) ?? NSItemProvider()
                }
                pillButton("Copy File", action: { model.onCopyAudioFile?() })
                pillButton("Reveal", action: { model.onRevealAudioFile?() })
                Button {
                    model.onDismissAudioReady?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        case .done(let text):
            HStack(spacing: 6) {
                Image(systemName: "checkmark").foregroundStyle(.green)
                label(text)
            }
        case .learned(let text):
            HStack(spacing: 6) {
                Image(systemName: "character.book.closed").foregroundStyle(.indigo)
                label(text)
            }
        case .cancelled:
            HStack(spacing: 6) {
                Image(systemName: "xmark").foregroundStyle(.white.opacity(0.6))
                label("Cancelled")
            }
        case .message(let text):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                label(text)
            }
        case .hidden:
            EmptyView()
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.9))
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.white.opacity(0.16), in: Capsule())
            .buttonStyle(.plain)
    }
}

private struct Waveform: View {
    let levels: [CGFloat]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule()
                    .fill(.white.opacity(0.85))
                    .frame(width: 2.5, height: 3 + levels[i] * 19)
            }
        }
        .frame(height: 22)
        .animation(.linear(duration: 1.0 / 30), value: levels)
    }
}

private struct PulsingDot: View {
    @State private var on = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 8, height: 8)
            .opacity(on ? 1 : 0.45)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { on = true }
            }
    }
}
