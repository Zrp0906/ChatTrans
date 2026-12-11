import Carbon
import Cocoa
import TransCore

/// Registers a single system-wide Carbon hotkey to summon the staging panel from any app.
public final class HotkeyManager {
    public static let shared = HotkeyManager()

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    // Four-char signature "CTRS"
    private let hotKeySignature: OSType = 0x43545253
    private let hotKeyID: UInt32 = 1

    private init() {
        installHandlerIfNeeded()
    }

    deinit {
        unregister()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    @discardableResult
    public func register(_ spec: HotkeySpec, handler: @escaping () -> Void) -> Bool {
        self.onTrigger = handler
        unregister()

        var carbonMods: UInt32 = 0
        if (spec.modifiers & HotkeySpec.cmdMask) != 0 { carbonMods |= UInt32(cmdKey) }
        if (spec.modifiers & HotkeySpec.shiftMask) != 0 { carbonMods |= UInt32(shiftKey) }
        if (spec.modifiers & HotkeySpec.optionMask) != 0 { carbonMods |= UInt32(optionKey) }
        if (spec.modifiers & HotkeySpec.controlMask) != 0 { carbonMods |= UInt32(controlKey) }

        let id = EventHotKeyID(signature: hotKeySignature, id: hotKeyID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            spec.keyCode,
            carbonMods,
            id,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        if status == noErr, let ref {
            self.hotKeyRef = ref
            return true
        }
        return false
    }

    public func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard err == noErr else { return err }
            if hkID.signature == HotkeyManager.shared.hotKeySignature && hkID.id == HotkeyManager.shared.hotKeyID {
                DispatchQueue.main.async {
                    HotkeyManager.shared.onTrigger?()
                }
                return noErr
            }
            return OSStatus(eventNotHandledErr)
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }
}
