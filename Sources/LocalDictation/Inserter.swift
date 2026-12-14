import AppKit
import CoreGraphics

/// Inserts text into the focused app by pasting, then restores the clipboard
/// (or runs an optional follow-up handoff such as copying a hybrid audio WAV).
enum Inserter {
    static func insert(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        restoreDelay: TimeInterval = 0.5,
        postPaste: () -> Void = postCommandV,
        afterPaste: (() -> Bool)? = nil
    ) {
        let saved = snapshot(pasteboard)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let ourChange = pasteboard.changeCount

        postPaste()

        // Give the target app time to read the pasted text, then either hand off
        // the clipboard (if `afterPaste` succeeds) or restore the user's previous clipboard,
        // unless something else has written to it in the meantime.
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            finishPaste(saved: saved, to: pasteboard, ifChangeCountIs: ourChange, afterPaste: afterPaste)
        }
    }

    static func snapshot(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        pasteboard.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        } ?? []
    }

    @discardableResult
    static func finishPaste(
        saved: [NSPasteboardItem],
        to pasteboard: NSPasteboard,
        ifChangeCountIs expectedChange: Int,
        afterPaste: (() -> Bool)? = nil
    ) -> Bool {
        guard pasteboard.changeCount == expectedChange else { return false }
        if let afterPaste, afterPaste() {
            return true
        }
        pasteboard.clearContents()
        if !saved.isEmpty { pasteboard.writeObjects(saved) }
        return true
    }

    @discardableResult
    static func restore(_ saved: [NSPasteboardItem], to pasteboard: NSPasteboard, ifChangeCountIs expectedChange: Int) -> Bool {
        finishPaste(saved: saved, to: pasteboard, ifChangeCountIs: expectedChange)
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
