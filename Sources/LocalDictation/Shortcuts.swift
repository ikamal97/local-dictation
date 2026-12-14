import Carbon
import Foundation

/// System-wide keyboard shortcuts via Carbon hot keys. The key press is consumed, so the
/// focused app never sees it.
final class Shortcuts {
    struct Registration {
        fileprivate let id: UInt32
        fileprivate let ref: EventHotKeyRef
    }

    private var registrations: [UInt32: EventHotKeyRef] = [:]
    private static var nextID: UInt32 = 1
    private static var actions: [UInt32: () -> Void] = [:]
    private static var handlerInstalled = false

    /// `keyCode` is a virtual key code (e.g. kVK_ANSI_V); `modifiers` uses Carbon masks (cmdKey, controlKey...).
    /// Returns a registration handle on success, or nil if another app already owns the shortcut.
    @discardableResult
    func register(keyCode: Int, modifiers: Int, action: @escaping () -> Void) -> Registration? {
        Self.installHandler()
        let id = Self.nextID
        Self.nextID &+= 1
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4C445354), id: id)  // 'LDST'
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            Self.actions[id] = action
            registrations[id] = ref
            return Registration(id: id, ref: ref)
        } else {
            Log.info("shortcuts: could not register key \(keyCode) (status \(status)); another app may own it")
            return nil
        }
    }

    func unregister(_ registration: Registration) {
        if let ref = registrations.removeValue(forKey: registration.id) {
            UnregisterEventHotKey(ref)
        }
        Self.actions.removeValue(forKey: registration.id)
    }

    private static func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            Shortcuts.actions[hotKeyID.id]?()
            return noErr
        }, 1, &spec, nil, nil)
    }
}
