import AppKit
import Foundation
import Testing
@testable import LocalDictation

@MainActor
struct OverlayTests {
    @Test func createsFreshPanelPerPresentationAndTearsDownWhenHidden() {
        _ = NSApplication.shared
        let overlay = Overlay(levelSource: { 0 })
        defer { overlay.show(.hidden) }

        // No lingering ordered-out NSPanel before the first show.
        #expect(overlay.activePanelForTesting == nil)

        overlay.show(.recording(handsFree: false))
        let firstPanel = overlay.activePanelForTesting
        #expect(firstPanel != nil)
        if let firstPanel {
            #expect(firstPanel.level == .screenSaver)
            #expect(firstPanel.canHide == false)
            #expect(firstPanel.isReleasedWhenClosed == false)
            #expect(firstPanel.hidesOnDeactivate == false)
            #expect(firstPanel.ignoresMouseEvents == true)
            #expect(firstPanel.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(firstPanel.collectionBehavior.contains(.fullScreenAuxiliary))
            #expect(firstPanel.collectionBehavior.contains(.canJoinAllApplications))
            #expect(firstPanel.frame.width == 340)
            #expect(firstPanel.frame.height == 64)
        }

        // Transitions within an active take reuse the live panel without flicker.
        overlay.show(.recording(handsFree: true))
        #expect(overlay.activePanelForTesting === firstPanel)

        overlay.show(.processing())
        #expect(overlay.activePanelForTesting === firstPanel)

        // Notices must not interrupt recording or processing.
        overlay.notice(.done("Ignored"))
        #expect(overlay.activePanelForTesting === firstPanel)

        // Hiding closes and clears the panel so WindowServer cannot leave a stale window
        // evicted from native full-screen Spaces across sleep/wake or display changes.
        overlay.show(.hidden)
        #expect(overlay.activePanelForTesting == nil)

        // Next presentation builds a brand-new NSPanel instance.
        overlay.show(.recording(handsFree: false))
        let secondPanel = overlay.activePanelForTesting
        #expect(secondPanel != nil)
        #expect(secondPanel !== firstPanel)
    }

    @Test func audioReadyExpandsPanelAndEnablesMouseInteraction() {
        _ = NSApplication.shared
        let overlay = Overlay(levelSource: { 0 })
        defer { overlay.show(.hidden) }

        let now = Date()
        let prompt = AudioPrompt(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/test.wav"),
            createdAt: now,
            expiresAt: now.addingTimeInterval(300),
            durationSeconds: 3.2,
            sampleRate: 16_000,
            byteCount: 1024,
            mode: .audioOnly,
            transcript: nil
        )

        overlay.show(.recording(handsFree: false, mode: .audioOnly))
        #expect(overlay.activePanelForTesting?.ignoresMouseEvents == true)
        #expect(overlay.activePanelForTesting?.frame.width == 340)

        overlay.show(.audioReady(.init(prompt: prompt, summary: "Audio WAV ready (3.2 s)")))
        #expect(overlay.activePanelForTesting?.ignoresMouseEvents == false)
        #expect(overlay.activePanelForTesting?.frame.width == 500)

        overlay.dismissAudioReadyIfVisible()
        #expect(overlay.activePanelForTesting == nil)
    }

    @Test func screenMatchingFlipsCGCoordinatesAcrossStackedDisplays() {
        let primary = NSRect(x: 0, y: 0, width: 1710, height: 1107)
        let externalAbove = NSRect(x: -104, y: 1107, width: 2560, height: 1440)
        let screens = [primary, externalAbove]

        // Native full-screen window on primary built-in display (CG y=34..1107).
        let builtInBounds = CGRect(x: 0, y: 34, width: 1710, height: 1073)
        #expect(Overlay.bestScreenIndex(forCGWindowBounds: builtInBounds, primaryFrame: primary, screenFrames: screens) == 0)

        // Window on the external display stacked above primary (negative CG y).
        let externalBounds = CGRect(x: -104, y: -1410, width: 2560, height: 1410)
        #expect(Overlay.bestScreenIndex(forCGWindowBounds: externalBounds, primaryFrame: primary, screenFrames: screens) == 1)

        // Panel frame sits bottom-center, 28pt above the visible bottom edge.
        let frame = Overlay.panelFrame(forVisibleFrame: NSRect(x: 0, y: 0, width: 1710, height: 1073), width: 340)
        #expect(frame == NSRect(x: 685, y: 28, width: 340, height: 64))
    }
}
