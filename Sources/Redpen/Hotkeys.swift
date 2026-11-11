import AppKit
import Carbon.HIToolbox

/// System-wide keyboard shortcuts, all with Control+Option. Carbon hot keys are the supported
/// way to receive a shortcut while another app has focus, and they need no extra permission.
final class Hotkeys {
    /// Shown in the settings window and the welcome guide.
    static let list: [(keys: String, action: String)] = [
        ("⌃⌥P", "Proofread with Claude"),
        ("⌃⌥R", "Rewrite with Claude"),
        ("⌃⌥N", "Open the next issue"),
        ("⌃⌥A", "Accept the fix on the open card"),
    ]

    private var handlers: [UInt32: () -> Void] = [:]

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // A C callback cannot capture `self`, so it arrives through the user-data pointer.
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            if let userData { Unmanaged<Hotkeys>.fromOpaque(userData).takeUnretainedValue().handlers[id.id]?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    /// Returns false when the shortcut could not be registered, for example because another
    /// app already owns it.
    @discardableResult
    func register(_ keyCode: Int, _ action: @escaping () -> Void) -> Bool {
        let id = UInt32(handlers.count + 1)
        handlers[id] = action
        var reference: EventHotKeyRef?
        return RegisterEventHotKey(UInt32(keyCode), UInt32(controlKey | optionKey),
                                   EventHotKeyID(signature: OSType(0x5244_504E), id: id),  // "RDPN"
                                   GetApplicationEventTarget(), 0, &reference) == noErr
    }
}
