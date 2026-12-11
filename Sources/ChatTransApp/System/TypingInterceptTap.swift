import ApplicationServices
import Carbon
import Cocoa

/// Intercepts the first typing keystroke(s) when Translation Mode is ON and an external text input is focused,
/// swallows them so nothing leaks into the chat box, summons the staging bar, and replays them seamlessly
/// into the focused staging text view so the user's native macOS Chinese IME composes from keystroke #1.
public final class TypingInterceptTap: @unchecked Sendable {
    /// Marker placed on our own replayed / injected CGEvents so this tap never re-intercepts them.
    public static let syntheticEventTag: Int64 = 0x43545253 // "CTRS"

    /// All 26 US ANSI letter virtual key codes (every Chinese IME starts with letters a-z).
    private static let letterKeyCodes: Set<Int64> = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6
    ]

    private struct BufferedKey {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    private let lock = NSLock()
    private var _isArmed = false
    private var _isSelectionEnterArmed = false
    private var _isHandingOff = false
    private var _bufferedKeys: [BufferedKey] = []
    private var _swallowedKeyCodes: Set<CGKeyCode> = []

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var watchdogWorkItem: DispatchWorkItem?

    /// Invoked on MainActor on the very first typing keystroke to open & focus the staging bar.
    public var onTypingStarted: (@MainActor () -> Void)?
    /// Invoked on MainActor when bare Return/Enter is pressed right after a read-only mouse text selection.
    public var onSelectionEnterTriggered: (@MainActor () -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var isRunning: Bool {
        eventTap != nil
    }

    /// Arm or disarm interception (fast thread-safe toggle called from MainActor).
    public func setArmed(_ armed: Bool) {
        lock.lock()
        _isArmed = armed
        if !armed && !_isHandingOff {
            _bufferedKeys.removeAll()
            _swallowedKeyCodes.removeAll()
        }
        lock.unlock()
    }

    /// Arm or disarm bare Enter right after a read-only drag/double-click text selection.
    public func setSelectionEnterArmed(_ armed: Bool) {
        lock.lock()
        _isSelectionEnterArmed = armed
        lock.unlock()
    }

    /// Start the session CGEventTap. Requires Accessibility permission (`AXIsProcessTrusted()`).
    @discardableResult
    public func start() -> Bool {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        guard AccessibilityPermission.isTrusted else { return false }

        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) |
                   (CGEventMask(1) << CGEventType.keyUp.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let instance = Unmanaged<TypingInterceptTap>.fromOpaque(refcon).takeUnretainedValue()
                return instance.handleEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        lock.lock()
        _isArmed = false
        _isSelectionEnterArmed = false
        _isHandingOff = false
        _bufferedKeys.removeAll()
        _swallowedKeyCodes.removeAll()
        lock.unlock()

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    /// Called by StagingPanelController as soon as StagingTextView is focused and ready to receive input.
    /// Drains any buffered initial keys and replays them through macOS HID pipeline so the user's Chinese IME handles them natively.
    @MainActor
    public func flushAndReplayBufferedKeys() {
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        lock.lock()
        let keys = _bufferedKeys
        _bufferedKeys.removeAll()
        _isHandingOff = false
        _isArmed = false
        lock.unlock()

        guard !keys.isEmpty else { return }

        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        for item in keys {
            if let down = CGEvent(keyboardEventSource: source, virtualKey: item.keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: item.keyCode, keyDown: false) {
                down.flags = item.flags
                up.flags = item.flags
                down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    /// Cancels an in-progress handoff safely if the staging bar could not open.
    @MainActor
    public func cancelHandoff() {
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil

        lock.lock()
        _isHandingOff = false
        _bufferedKeys.removeAll()
        _swallowedKeyCodes.removeAll()
        lock.unlock()
    }

    // MARK: - Tap Callback (runs synchronously on main runloop; must be ultra-fast < 0.1ms!)

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Always pass through our own synthetic replayed / injected events
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        let rawKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let keyCode = CGKeyCode(rawKeyCode)

        if type == .keyUp {
            lock.lock()
            let wasSwallowed = _swallowedKeyCodes.remove(keyCode) != nil
            lock.unlock()
            return wasSwallowed ? nil : Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        // Never intercept Command / Control / Option shortcuts (e.g. ⌘C, ⌘V, ⌥Space, ⌃Space)
        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) {
            // Any shortcut (e.g. Cmd+C) cancels pending post-selection Enter trigger
            lock.lock()
            _isSelectionEnterArmed = false
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        // Check bare Return/Enter right after read-only drag/double-click selection -> translate selected text!
        let isReturnKey = (rawKeyCode == Int64(kVK_Return) || rawKeyCode == Int64(kVK_ANSI_KeypadEnter))
        if isReturnKey && !flags.contains(.maskShift) {
            lock.lock()
            let shouldTriggerSelection = _isSelectionEnterArmed && !_isHandingOff
            if shouldTriggerSelection {
                _isSelectionEnterArmed = false
                _swallowedKeyCodes.insert(keyCode)
            }
            lock.unlock()

            if shouldTriggerSelection {
                Task { @MainActor [weak self] in
                    self?.onSelectionEnterTriggered?()
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // Any other key clears pending selection-Enter trigger
        lock.lock()
        _isSelectionEnterArmed = false
        lock.unlock()

        // Only trigger staging bar on letter keys (a-z); Backspace/Space/Esc/Arrows pass cleanly when hidden
        guard Self.letterKeyCodes.contains(rawKeyCode) else {
            return Unmanaged.passUnretained(event)
        }

        let shiftOnly: CGEventFlags = flags.contains(.maskShift) ? .maskShift : []

        lock.lock()
        if _isHandingOff {
            // Buffer additional fast keystrokes arriving during the ~25ms staging-panel activation window
            _bufferedKeys.append(BufferedKey(keyCode: keyCode, flags: shiftOnly))
            _swallowedKeyCodes.insert(keyCode)
            lock.unlock()
            return nil
        }

        guard _isArmed else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        // First typing keystroke! Swallow it, enter handoff state, and open staging bar immediately.
        _isHandingOff = true
        _bufferedKeys = [BufferedKey(keyCode: keyCode, flags: shiftOnly)]
        _swallowedKeyCodes.insert(keyCode)
        lock.unlock()

        // Safety watchdog ensures keyboard can never get stuck in handoff state
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancelHandoff()
            }
        }
        watchdogWorkItem?.cancel()
        watchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: watchdog)

        Task { @MainActor [weak self] in
            self?.onTypingStarted?()
        }
        return nil
    }
}
