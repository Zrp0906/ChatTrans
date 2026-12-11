import Carbon
import Cocoa
import TransCore

/// Named global hotkey slots managed by Carbon `RegisterEventHotKey`.
public enum HotkeySlot: UInt32, CaseIterable {
    case toggleTranslationMode = 1
    case selectionTranslate = 2
    case mainWindow = 3
}

/// Registers multiple system-wide Carbon hotkeys cleanly without needing Input Monitoring permission.
public final class HotkeyManager {
    public static let shared = HotkeyManager()

    private var hotKeyRefs: [HotkeySlot: EventHotKeyRef] = [:]
    private var registeredSpecs: [HotkeySlot: HotkeySpec] = [:]
    private var handlers: [HotkeySlot: () -> Void] = [:]
    private var suspendedSpecs: [HotkeySlot: HotkeySpec] = [:]
    private var isSuspended = false
    private var eventHandlerRef: EventHandlerRef?

    // Four-char signature "CTRS"
    private let hotKeySignature: OSType = 0x43545253

    private init() {
        installHandlerIfNeeded()
    }

    deinit {
        unregisterAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    @discardableResult
    public func register(_ spec: HotkeySpec, for slot: HotkeySlot, handler: @escaping () -> Void) -> Bool {
        let previousSpec = registeredSpecs[slot]
        let previousHandler = handlers[slot]

        // Already registered with this exact shortcut: just refresh handler
        if !isSuspended, previousSpec == spec, hotKeyRefs[slot] != nil {
            handlers[slot] = handler
            return true
        }

        if isSuspended {
            handlers[slot] = handler
            suspendedSpecs[slot] = spec
            registeredSpecs[slot] = spec
            return true
        }

        handlers[slot] = handler
        unregister(slot)

        if registerCarbonHotKey(spec, for: slot) {
            registeredSpecs[slot] = spec
            return true
        }

        // Roll back cleanly so a failed hotkey edit NEVER kills the previously working shortcut!
        if let previousSpec, let previousHandler {
            handlers[slot] = previousHandler
            if registerCarbonHotKey(previousSpec, for: slot) {
                registeredSpecs[slot] = previousSpec
            }
        }
        return false
    }

    private func registerCarbonHotKey(_ spec: HotkeySpec, for slot: HotkeySlot) -> Bool {
        var carbonMods: UInt32 = 0
        if (spec.modifiers & HotkeySpec.cmdMask) != 0 { carbonMods |= UInt32(cmdKey) }
        if (spec.modifiers & HotkeySpec.shiftMask) != 0 { carbonMods |= UInt32(shiftKey) }
        if (spec.modifiers & HotkeySpec.optionMask) != 0 { carbonMods |= UInt32(optionKey) }
        if (spec.modifiers & HotkeySpec.controlMask) != 0 { carbonMods |= UInt32(controlKey) }

        let id = EventHotKeyID(signature: hotKeySignature, id: slot.rawValue)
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
            hotKeyRefs[slot] = ref
            return true
        }
        return false
    }

    public func unregister(_ slot: HotkeySlot) {
        if let ref = hotKeyRefs.removeValue(forKey: slot) {
            UnregisterEventHotKey(ref)
        }
        registeredSpecs.removeValue(forKey: slot)
    }

    public func unregisterAll() {
        for slot in Array(hotKeyRefs.keys) {
            unregister(slot)
        }
        suspendedSpecs.removeAll()
        isSuspended = false
    }

    /// Temporarily unregisters active Carbon hotkeys while recording a new shortcut in Settings
    /// so pressing an already-bound shortcut is captured instead of executing its global action.
    public func suspendAll() {
        guard !isSuspended else { return }
        isSuspended = true
        suspendedSpecs = registeredSpecs
        for slot in Array(hotKeyRefs.keys) {
            if let ref = hotKeyRefs.removeValue(forKey: slot) {
                UnregisterEventHotKey(ref)
            }
        }
    }

    public func resumeAll() {
        guard isSuspended else { return }
        isSuspended = false
        let toRestore = suspendedSpecs
        suspendedSpecs.removeAll()
        for (slot, spec) in toRestore {
            if hotKeyRefs[slot] == nil, registerCarbonHotKey(spec, for: slot) {
                registeredSpecs[slot] = spec
            }
        }
    }

    private func dispatch(id: UInt32) {
        guard let slot = HotkeySlot(rawValue: id),
              let handler = handlers[slot] else { return }
        DispatchQueue.main.async {
            handler()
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
            if hkID.signature == HotkeyManager.shared.hotKeySignature {
                HotkeyManager.shared.dispatch(id: hkID.id)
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
