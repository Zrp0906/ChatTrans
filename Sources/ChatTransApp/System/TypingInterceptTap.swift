import ApplicationServices
import Carbon
import Cocoa

/// Intercepts the first typing keystroke(s) when Translation Mode is ON and an external text input is focused,
/// or bare Enter right after a read-only mouse selection when Selection Translate is ON.
///
/// SAFETY DESIGN:
/// - Runs its `CGEventTap` on a dedicated high-priority background `Thread` & `CFRunLoop`, completely isolated
///   from the Main Thread so UI/AX work can NEVER stall macOS keyboard, Space switching, or mouse clicks.
/// - Zero I/O, zero AX calls, and zero blocking inside the tap callback (< 0.02ms).
/// - Self-expiring 350ms handoff deadline checked inside the tap thread so handoff can NEVER get stuck.
/// - Circuit-breaker on `.tapDisabledByTimeout` stops cleanly and marks `_isRunning = false` so recovery is automatic.
/// - Uses weak context wrapper so `deinit` can never use-after-free in the C callback.
/// - Uses `.privateState` CGEventSource so global hardware modifier flags can NEVER stick.
public final class TypingInterceptTap: @unchecked Sendable {
    /// Marker placed on our own synthetic CGEvents so this tap never re-intercepts them.
    public static let syntheticEventTag: Int64 = 0x43545253 // "CTRS"

    /// All 26 US ANSI letter virtual key codes (every Chinese IME starts with letters a-z).
    private static let letterKeyCodes: Set<Int64> = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6
    ]

    /// Additional keys buffered while staging panel is activating (~30-80ms) so fast typists' Space / candidate digits / Backspace never leak into the underlying chat box.
    private static let handoffContinuationKeyCodes: Set<Int64> = letterKeyCodes.union([
        Int64(kVK_Space), Int64(kVK_Delete),
        Int64(kVK_ANSI_0), Int64(kVK_ANSI_1), Int64(kVK_ANSI_2), Int64(kVK_ANSI_3), Int64(kVK_ANSI_4),
        Int64(kVK_ANSI_5), Int64(kVK_ANSI_6), Int64(kVK_ANSI_7), Int64(kVK_ANSI_8), Int64(kVK_ANSI_9),
        Int64(kVK_ANSI_Comma), Int64(kVK_ANSI_Period), Int64(kVK_ANSI_Semicolon), Int64(kVK_ANSI_Quote),
        Int64(kVK_ANSI_Slash), Int64(kVK_ANSI_Minus), Int64(kVK_ANSI_Equal),
        Int64(kVK_ANSI_LeftBracket), Int64(kVK_ANSI_RightBracket)
    ])

    private struct BufferedKey {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    private final class TapCallbackContext {
        weak var owner: TypingInterceptTap?
        init(_ owner: TypingInterceptTap) { self.owner = owner }
    }

    private final class StartResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _started = false
        var started: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _started }
            set { lock.lock(); _started = newValue; lock.unlock() }
        }
    }

    /// Common Cmd shortcuts that jump focus to a search/address bar (Cmd+L / Cmd+K / Cmd+F) so caret anchor stays synced.
    private static let focusJumpCmdKeyCodes: Set<Int64> = [
        Int64(kVK_ANSI_L), Int64(kVK_ANSI_K), Int64(kVK_ANSI_F)
    ]

    private let lock = NSLock()
    private var _isArmed = false
    private var _isSelectionEnterArmed = false
    private var _isHandingOff = false
    private var _handoffGeneration: UInt64 = 0
    private var _handoffDeadline: CFAbsoluteTime = 0
    private var _bufferedKeys: [BufferedKey] = []
    private var _swallowedKeyCodes: Set<CGKeyCode> = []
    private var _recentTimeoutTimestamps: [CFAbsoluteTime] = []

    // Tap thread & runloop state (protected by `lifecycleLock`)
    private let lifecycleLock = NSLock()
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var _isRunning = false
    private var _stopRequested = false

    /// Invoked on MainActor on the very first typing keystroke to open & focus the staging bar.
    public var onTypingStarted: (@MainActor () -> Void)?
    /// Invoked on MainActor when bare Return/Enter is pressed right after a read-only mouse text selection.
    public var onSelectionEnterTriggered: (@MainActor () -> Void)?
    /// Invoked on MainActor when Tab / Esc / Cmd+L/K/F moves focus so secure-field status & caret anchor stay fresh.
    public var onFocusNavKeyPressed: (@MainActor () -> Void)?
    /// Invoked on MainActor if macOS forcefully disabled the tap and the circuit breaker stopped the tap thread.
    public var onTapStoppedUnexpectedly: (@MainActor () -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _isRunning
    }

    public var isHandingOff: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isHandingOff
    }

    /// Arm or disarm typing interception (fast thread-safe toggle called from MainActor/background).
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

    /// Re-enables the Mach event tap if macOS silently disabled it (e.g. after sleep/wake) while the tap thread is still running.
    public func ensureEnabledIfRunning() {
        lifecycleLock.lock()
        let tap = _isRunning ? eventTap : nil
        lifecycleLock.unlock()
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    /// Start the session CGEventTap on its own dedicated background Thread/CFRunLoop.
    @discardableResult
    public func start() -> Bool {
        lifecycleLock.lock()
        if _isRunning {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            lifecycleLock.unlock()
            return true
        }
        _stopRequested = false
        lifecycleLock.unlock()

        guard AccessibilityPermission.isTrusted else { return false }

        let readySemaphore = DispatchSemaphore(value: 0)
        let resultBox = StartResultBox()

        let thread = Thread { [weak self] in
            guard let self else {
                readySemaphore.signal()
                return
            }

            let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) |
                       (CGEventMask(1) << CGEventType.keyUp.rawValue)
            let context = TapCallbackContext(self)
            let userInfo = Unmanaged.passRetained(context).toOpaque()

            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon in
                    guard let refcon else {
                        return Unmanaged.passUnretained(event)
                    }
                    let ctx = Unmanaged<TapCallbackContext>.fromOpaque(refcon).takeUnretainedValue()
                    guard let owner = ctx.owner else {
                        return Unmanaged.passUnretained(event)
                    }
                    return owner.handleEvent(type: type, event: event)
                },
                userInfo: userInfo
            ) else {
                Unmanaged<TapCallbackContext>.fromOpaque(userInfo).release()
                readySemaphore.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(rl, source, .commonModes)

            self.lifecycleLock.lock()
            if self._stopRequested {
                self.lifecycleLock.unlock()
                CFRunLoopRemoveSource(rl, source, .commonModes)
                CFMachPortInvalidate(tap)
                Unmanaged<TapCallbackContext>.fromOpaque(userInfo).release()
                readySemaphore.signal()
                return
            }
            self.eventTap = tap
            self.runLoopSource = source
            self.tapRunLoop = rl
            self._isRunning = true
            self.lifecycleLock.unlock()

            CGEvent.tapEnable(tap: tap, enable: true)

            // Signal readiness from inside CFRunLoopRun() so stop() can never race ahead of CFRunLoopRun()!
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
                resultBox.started = true
                readySemaphore.signal()
            }
            CFRunLoopWakeUp(rl)

            CFRunLoopRun()

            // Cleanup on thread exit: invalidate mach port BEFORE releasing callback context!
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(tap)
            Unmanaged<TapCallbackContext>.fromOpaque(userInfo).release()

            self.lifecycleLock.lock()
            if self.eventTap === tap {
                self.eventTap = nil
                self.runLoopSource = nil
                self.tapRunLoop = nil
                self.tapThread = nil
                self._isRunning = false
            }
            self.lifecycleLock.unlock()
        }

        thread.name = "com.chattrans.eventtap"
        thread.qualityOfService = .userInteractive

        lifecycleLock.lock()
        self.tapThread = thread
        lifecycleLock.unlock()

        thread.start()
        _ = readySemaphore.wait(timeout: .now() + 0.5)
        return resultBox.started
    }

    public func stop() {
        lock.lock()
        _isArmed = false
        _isSelectionEnterArmed = false
        _isHandingOff = false
        _handoffGeneration &+= 1
        _handoffDeadline = 0
        _bufferedKeys.removeAll()
        _swallowedKeyCodes.removeAll()
        _recentTimeoutTimestamps.removeAll()
        lock.unlock()

        lifecycleLock.lock()
        _stopRequested = true
        let tap = eventTap
        let rl = tapRunLoop
        _isRunning = false
        lifecycleLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl {
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
    }

    /// Drains any buffered initial keys and replays them directly to our own process using `.privateState`
    /// so the user's native macOS Chinese IME composes them without ever touching global HID modifier state.
    @MainActor
    public func flushAndReplayBufferedKeys() {
        lock.lock()
        let keys = _bufferedKeys
        _bufferedKeys.removeAll()
        _isHandingOff = false
        _handoffDeadline = 0
        _isArmed = false
        lock.unlock()

        guard !keys.isEmpty else { return }

        guard let source = CGEventSource(stateID: .privateState) else { return }
        for item in keys {
            if let down = CGEvent(keyboardEventSource: source, virtualKey: item.keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: item.keyCode, keyDown: false) {
                down.flags = item.flags
                up.flags = item.flags
                down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                down.post(tap: .cgSessionEventTap)
                up.post(tap: .cgSessionEventTap)
            }
        }
    }

    /// Cancels an in-progress handoff safely if the staging bar could not open.
    @MainActor
    public func cancelHandoff() {
        lock.lock()
        _isHandingOff = false
        _handoffGeneration &+= 1
        _handoffDeadline = 0
        _bufferedKeys.removeAll()
        _swallowedKeyCodes.removeAll()
        lock.unlock()
    }

    // MARK: - Tap Callback (runs on dedicated tapThread; strictly non-blocking < 0.02ms)

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            _isHandingOff = false
            _handoffGeneration &+= 1
            _handoffDeadline = 0
            _bufferedKeys.removeAll()
            _swallowedKeyCodes.removeAll()

            var tooManyTimeouts = false
            if type == .tapDisabledByTimeout {
                _recentTimeoutTimestamps = _recentTimeoutTimestamps.filter { now - $0 < 10.0 }
                _recentTimeoutTimestamps.append(now)
                tooManyTimeouts = _recentTimeoutTimestamps.count >= 3
            }
            lock.unlock()

            lifecycleLock.lock()
            let tap = eventTap
            let rl = tapRunLoop
            let running = _isRunning && !_stopRequested
            if running && (tooManyTimeouts || type == .tapDisabledByUserInput) {
                // Stop cleanly and mark not-running so AppDelegate can automatically recover
                _isRunning = false
                lifecycleLock.unlock()
                if let rl {
                    CFRunLoopStop(rl)
                }
                Task { @MainActor [weak self] in
                    self?.onTapStoppedUnexpectedly?()
                }
                return Unmanaged.passUnretained(event)
            }
            lifecycleLock.unlock()

            // Re-enable once on transient timeout
            if running, !tooManyTimeouts, type == .tapDisabledByTimeout, let tap {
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

        // Never intercept Command / Control / Option / Fn(Globe) shortcuts (Spaces, Cmd+Tab, Cmd+C/V, etc.).
        // On Cmd+L/K/F (jump to address/search bar), notify focus monitor to refresh caret anchor & password check.
        let flags = event.flags
        if flags.contains(.maskCommand) ||
           flags.contains(.maskControl) ||
           flags.contains(.maskAlternate) ||
           flags.contains(.maskSecondaryFn) {
            lock.lock()
            _isSelectionEnterArmed = false
            let shouldRefreshAnchor = flags.contains(.maskCommand) && !_isHandingOff && Self.focusJumpCmdKeyCodes.contains(rawKeyCode)
            lock.unlock()
            if shouldRefreshAnchor {
                Task { @MainActor [weak self] in
                    self?.onFocusNavKeyPressed?()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let now = CFAbsoluteTimeGetCurrent()

        // Check bare Return/Enter right after read-only drag/double-click selection -> translate selected text!
        let isReturnKey = (rawKeyCode == Int64(kVK_Return) || rawKeyCode == Int64(kVK_ANSI_KeypadEnter))
        if isReturnKey && !flags.contains(.maskShift) {
            lock.lock()
            if _isHandingOff && now > _handoffDeadline {
                _isHandingOff = false
                _bufferedKeys.removeAll()
            }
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

        // Notify focus monitor on Tab / Escape without needing a second global NSEvent key monitor
        if rawKeyCode == Int64(kVK_Tab) || rawKeyCode == Int64(kVK_Escape) {
            lock.lock()
            _isSelectionEnterArmed = false
            if rawKeyCode == Int64(kVK_Escape) && _isHandingOff {
                _isHandingOff = false
                _handoffGeneration &+= 1
                _handoffDeadline = 0
                _bufferedKeys.removeAll()
                _swallowedKeyCodes.removeAll()
            }
            let notifyFocus = _isArmed || !_isHandingOff
            lock.unlock()
            if notifyFocus {
                Task { @MainActor [weak self] in
                    self?.onFocusNavKeyPressed?()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Any other key clears pending selection-Enter trigger
        let shiftOnly: CGEventFlags = flags.contains(.maskShift) ? .maskShift : []

        lock.lock()
        _isSelectionEnterArmed = false
        if _isHandingOff && now > _handoffDeadline {
            // Self-expiring safety watchdog inside the tap thread itself
            _isHandingOff = false
            _handoffGeneration &+= 1
            _handoffDeadline = 0
            _bufferedKeys.removeAll()
            _swallowedKeyCodes.removeAll()
        }

        // While staging bar is activating, buffer continuation keys (letters, Space, candidate digits, Backspace, punctuation)
        // so fast typists never leak Space or numbers into the underlying chat box!
        if _isHandingOff {
            if Self.handoffContinuationKeyCodes.contains(rawKeyCode), _bufferedKeys.count < 24 {
                _bufferedKeys.append(BufferedKey(keyCode: keyCode, flags: shiftOnly))
                _swallowedKeyCodes.insert(keyCode)
                lock.unlock()
                return nil
            }
            if !Self.handoffContinuationKeyCodes.contains(rawKeyCode) {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            _isHandingOff = false
            _handoffGeneration &+= 1
            _bufferedKeys.removeAll()
            _swallowedKeyCodes.removeAll()
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        // Only trigger staging bar on letter keys (a-z); Backspace/Space/Arrows pass cleanly when idle
        guard _isArmed, Self.letterKeyCodes.contains(rawKeyCode) else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        // First typing keystroke! Swallow it, set self-expiring 350ms handoff window, and summon staging bar.
        _isHandingOff = true
        _handoffGeneration &+= 1
        let gen = _handoffGeneration
        _handoffDeadline = now + 0.35
        _bufferedKeys = [BufferedKey(keyCode: keyCode, flags: shiftOnly)]
        _swallowedKeyCodes.insert(keyCode)
        lock.unlock()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let stillActive = self.lock.withLock {
                self._isHandingOff && self._handoffGeneration == gen
            }
            guard stillActive else { return }
            self.onTypingStarted?()
        }
        return nil
    }
}
