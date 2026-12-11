import ApplicationServices
import Carbon
import Cocoa
import TransCore

/// Snapshot of a currently focused editable text input in another application.
public struct FocusedInputInfo: Equatable, @unchecked Sendable {
    public let app: NSRunningApplication
    public let anchor: CaretLocator.Anchor
    public let fingerprint: String

    public static func == (lhs: FocusedInputInfo, rhs: FocusedInputInfo) -> Bool {
        lhs.app.processIdentifier == rhs.app.processIdentifier &&
        lhs.fingerprint == rhs.fingerprint &&
        abs(lhs.anchor.rect.origin.x - rhs.anchor.rect.origin.x) < 4 &&
        abs(lhs.anchor.rect.origin.y - rhs.anchor.rect.origin.y) < 4
    }
}

/// Quietly tracks whether an editable text input in another macOS application currently has focus.
///
/// SAFETY DESIGN:
/// - ALL Accessibility IPC runs on a dedicated serial background `.utility` queue with strict 150ms timeouts,
///   NEVER blocking the Main Thread or WindowServer.
/// - Requests are coalesced (`isEvaluating`) so slow external apps can never build a backlog.
/// - Never sets `AXEnhancedUserInterface`.
@MainActor
public final class InputFocusMonitor {
    public private(set) var currentInput: FocusedInputInfo?
    public var onInputFocusChanged: ((FocusedInputInfo?) -> Void)?

    private let axQueue = DispatchQueue(label: "com.chattrans.ax-focus", qos: .utility)
    private var isRunning = false
    private var isSystemAsleep = false
    private var isEvaluating = false
    private var needsAnotherEvaluation = false
    private var evaluationGeneration: UInt64 = 0
    private var pollTimer: Timer?
    private var debounceWorkItem: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var mouseMonitor: Any?

    public init() {}

    deinit {
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
        debounceWorkItem?.cancel()
        pollTimer?.invalidate()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        isSystemAsleep = false

        let wsCenter = NSWorkspace.shared.notificationCenter

        // 1. App activation changes: immediately disarm stale previous app, then re-evaluate
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.evaluationGeneration &+= 1
                self.currentInput = nil
                self.onInputFocusChanged?(nil)
                self.scheduleDebouncedEvaluation(delay: 0.05)
            }
        })

        // 2. Sleep / display off / session switch -> pause background fallback polling to save battery
        for sleepName in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ] {
            workspaceObservers.append(wsCenter.addObserver(
                forName: sleepName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSystemAsleep = true
                    self.evaluationGeneration &+= 1
                    self.currentInput = nil
                    self.onInputFocusChanged?(nil)
                    self.debounceWorkItem?.cancel()
                }
            })
        }

        for wakeName in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ] {
            workspaceObservers.append(wsCenter.addObserver(
                forName: wakeName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSystemAsleep = false
                    self?.scheduleDebouncedEvaluation(delay: 0.15)
                }
            })
        }

        // 3. Mouse clicks in other apps (debounced so rapid clicks never queue redundant AX calls)
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            self?.scheduleDebouncedEvaluation(delay: 0.05)
        }

        // 4. Low-power 4s fallback sync with 1.5s OS timer coalescing tolerance; completely skipped while user is idle (>12s) or asleep!
        let timer = Timer(timeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateIfUserActive()
            }
        }
        timer.tolerance = 1.5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        evaluateNow()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        isSystemAsleep = false
        isEvaluating = false
        needsAnotherEvaluation = false
        evaluationGeneration &+= 1
        currentInput = nil

        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        if let m = mouseMonitor {
            NSEvent.removeMonitor(m)
            mouseMonitor = nil
        }
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pollTimer?.invalidate()
        pollTimer = nil
        onInputFocusChanged?(nil)
    }

    /// Lightweight debounced re-evaluation triggered by focus navigation keys (Tab/Esc) or mouse clicks.
    public func scheduleDebouncedEvaluation(delay: TimeInterval = 0.055) {
        guard isRunning, !isSystemAsleep else { return }
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.evaluateNow()
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func evaluateIfUserActive() {
        guard isRunning, !isSystemAsleep else { return }
        // Skip all background AX IPC when the user has been idle for >12 seconds (watching video / reading / away)
        let idleSeconds = min(
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
            min(
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
            )
        )
        guard idleSeconds < 12.0 else { return }
        evaluateNow()
    }

    public func evaluateNow() {
        guard isRunning, !isSystemAsleep else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else {
            if currentInput != nil {
                currentInput = nil
                onInputFocusChanged?(nil)
            }
            return
        }
        if front.bundleIdentifier == Bundle.main.bundleIdentifier {
            currentInput = nil
            onInputFocusChanged?(nil)
            return
        }

        if isEvaluating {
            needsAnotherEvaluation = true
            return
        }
        isEvaluating = true
        needsAnotherEvaluation = false
        let gen = evaluationGeneration
        let frontPID = front.processIdentifier

        let primaryHeight = CaretLocator.resolvePrimaryScreenHeight()
        let myBundleID = Bundle.main.bundleIdentifier

        axQueue.async { [weak self] in
            let info = Self.inspectFocusedInputSync(
                frontmostApp: front,
                myBundleID: myBundleID,
                primaryScreenHeight: primaryHeight
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isEvaluating = false
                guard self.isRunning, !self.isSystemAsleep else { return }

                let stillSameFrontApp =
                    self.evaluationGeneration == gen &&
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID

                if stillSameFrontApp {
                    self.currentInput = info
                    self.onInputFocusChanged?(info)
                }

                if self.needsAnotherEvaluation || !stillSameFrontApp {
                    self.needsAnotherEvaluation = false
                    self.evaluateNow()
                }
            }
        }
    }

    /// Chat apps with custom Qt / canvas composers that often do not expose standard AXTextArea roles.
    nonisolated public static let customCanvasChatBundleIDs: Set<String> = [
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.tencent.WeWorkMac"
    ]

    /// Background-safe synchronous Accessibility inspection with strict 150ms IPC timeouts.
    nonisolated private static func inspectFocusedInputSync(
        frontmostApp app: NSRunningApplication,
        myBundleID: String?,
        primaryScreenHeight: CGFloat
    ) -> FocusedInputInfo? {
        guard AccessibilityPermission.isTrusted else { return nil }
        guard app.bundleIdentifier != myBundleID else { return nil }

        let bundleID = app.bundleIdentifier ?? ""
        let isCustomCanvasChat = customCanvasChatBundleIDs.contains(bundleID)

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        AXSafeHelper.enableManualAccessibilityOnceIfNeeded(pid: app.processIdentifier, bundleID: bundleID, axApp: axApp)

        let element = readFocusedElement(from: axApp, expectedPID: app.processIdentifier)

        // Never intercept secure password fields (element or ancestors) in any app, including custom chat apps
        if let element, isSecureElementOrAncestor(element) {
            return nil
        }

        let editableByAX = element.map { isEditableTextInputOrAncestor($0) } ?? false

        if !editableByAX {
            // For custom Qt/canvas chat apps like WeChat 4.x where AXFocusedUIElement is absent or non-standard,
            // arm typing interception whenever a normal chat window is active (bare a-z keys are only for typing).
            guard isCustomCanvasChat else { return nil }
        }

        let anchor = CaretLocator.locateActiveInput(frontmostApp: app, primaryScreenHeight: primaryScreenHeight)
        let windowTitle = readFocusedWindowTitle(from: axApp) ?? readStringAttribute(kAXTitleAttribute as CFString, from: axApp) ?? ""
        let role = element.flatMap { readStringAttribute(kAXRoleAttribute as CFString, from: $0) } ?? "custom-chat"
        let elemRect = element.map { readElementOriginBucket(from: $0) } ?? "window"
        let fingerprint = "\(app.processIdentifier)|\(windowTitle)|\(role)|\(elemRect)"

        return FocusedInputInfo(app: app, anchor: anchor, fingerprint: fingerprint)
    }

    /// Returns true strictly when `app`'s focused element is an editable text input (without the custom-canvas fallback).
    /// Runs with a strict 150ms timeout; safe to call on a background queue.
    nonisolated public static func isStandardEditableFocused(in app: NSRunningApplication) -> Bool {
        guard AccessibilityPermission.isTrusted else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        AXSafeHelper.enableManualAccessibilityOnceIfNeeded(
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier ?? "",
            axApp: axApp
        )
        guard let element = readFocusedElement(from: axApp, expectedPID: app.processIdentifier) else { return false }
        return isEditableTextInputOrAncestor(element)
    }

    /// Returns true if `app`'s currently focused element (or up to 2 ancestor levels) is a password / secure field.
    nonisolated public static func isSecureElementFocused(in app: NSRunningApplication) -> Bool {
        guard AccessibilityPermission.isTrusted else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        guard let element = readFocusedElement(from: axApp, expectedPID: app.processIdentifier) else { return false }
        return isSecureElementOrAncestor(element)
    }

    /// Checks `element` and up to 2 ancestor levels for `AXSecureTextField`.
    nonisolated public static func isSecureElementOrAncestor(_ element: AXUIElement) -> Bool {
        if isSecureField(element) {
            return true
        }
        var current = element
        for _ in 0..<2 {
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parentObj = parentVal,
                  CFGetTypeID(parentObj) == AXUIElementGetTypeID() else {
                break
            }
            let parent = unsafeBitCast(parentObj, to: AXUIElement.self)
            AXSafeHelper.configureTimeouts(for: parent, seconds: 0.15)
            if isSecureField(parent) {
                return true
            }
            current = parent
        }
        return false
    }

    // MARK: - Accessibility Element Inspection

    nonisolated private static func readFocusedElement(from axApp: AXUIElement, expectedPID: pid_t) -> AXUIElement? {
        var focusedValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
           let elemObj = focusedValue,
           CFGetTypeID(elemObj) == AXUIElementGetTypeID() {
            let elem = unsafeBitCast(elemObj, to: AXUIElement.self)
            AXSafeHelper.configureTimeouts(for: elem, seconds: 0.15)
            return elem
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXSafeHelper.configureTimeouts(for: systemWide, seconds: 0.15)
        var sysFocused: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &sysFocused) == .success,
           let elemObj = sysFocused,
           CFGetTypeID(elemObj) == AXUIElementGetTypeID() {
            let elem = unsafeBitCast(elemObj, to: AXUIElement.self)
            var elemPID: pid_t = 0
            if AXUIElementGetPid(elem, &elemPID) == .success, elemPID == expectedPID {
                AXSafeHelper.configureTimeouts(for: elem, seconds: 0.15)
                return elem
            }
        }

        return nil
    }

    nonisolated private static let editableRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXSearchField",
        "AXComboBox"
    ]

    nonisolated private static let nonTextRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXScrollBar",
        "AXPopUpButton", "AXMenuButton", "AXStepper", "AXColorWell",
        "AXDisclosureTriangle", "AXIncrementor", "AXTabGroup", "AXList",
        "AXOutline", "AXTable", "AXMenu", "AXMenuItem", "AXToolbar",
        "AXImage", "AXLink", "AXWindow", "AXApplication"
    ]

    nonisolated private static func isSecureField(_ element: AXUIElement) -> Bool {
        let role = readStringAttribute(kAXRoleAttribute as CFString, from: element) ?? ""
        let subrole = readStringAttribute(kAXSubroleAttribute as CFString, from: element) ?? ""
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Checks `element` and up to 2 ancestor levels (catches web/Electron contenteditable child nodes).
    nonisolated private static func isEditableTextInputOrAncestor(_ element: AXUIElement) -> Bool {
        if isEditableTextInput(element) {
            return true
        }
        var current = element
        for _ in 0..<2 {
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parentObj = parentVal,
                  CFGetTypeID(parentObj) == AXUIElementGetTypeID() else {
                break
            }
            let parent = unsafeBitCast(parentObj, to: AXUIElement.self)
            AXSafeHelper.configureTimeouts(for: parent, seconds: 0.15)
            if isSecureField(parent) { return false }
            let role = readStringAttribute(kAXRoleAttribute as CFString, from: parent) ?? ""
            if editableRoles.contains(role) {
                return true
            }
            if let editable = readBoolAttribute("AXEditable" as CFString, from: parent), editable {
                return true
            }
            current = parent
        }
        return false
    }

    nonisolated private static func isEditableTextInput(_ element: AXUIElement) -> Bool {
        let role = readStringAttribute(kAXRoleAttribute as CFString, from: element) ?? ""

        if isSecureField(element) {
            return false
        }

        if let enabled = readBoolAttribute(kAXEnabledAttribute as CFString, from: element), !enabled {
            return false
        }

        if nonTextRoles.contains(role) {
            return false
        }

        if editableRoles.contains(role) {
            return true
        }

        if let editable = readBoolAttribute("AXEditable" as CFString, from: element), editable {
            return true
        }

        var selectedTextSettable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &selectedTextSettable) == .success,
           selectedTextSettable.boolValue {
            return true
        }

        var valueSettable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueSettable) == .success,
           valueSettable.boolValue {
            var rangeVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeVal) == .success {
                return true
            }
        }

        return false
    }

    nonisolated private static func readStringAttribute(_ attr: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success,
              let str = value as? String else {
            return nil
        }
        return str
    }

    nonisolated private static func readBoolAttribute(_ attr: CFString, from element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success else {
            return nil
        }
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }

    nonisolated private static func readFocusedWindowTitle(from axApp: AXUIElement) -> String? {
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              let winObj = winVal,
              CFGetTypeID(winObj) == AXUIElementGetTypeID() else {
            return nil
        }
        let win = unsafeBitCast(winObj, to: AXUIElement.self)
        AXSafeHelper.configureTimeouts(for: win, seconds: 0.15)
        return readStringAttribute(kAXTitleAttribute as CFString, from: win)
    }

    nonisolated private static func readElementOriginBucket(from element: AXUIElement) -> String {
        var posVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              let posObj = posVal,
              CFGetTypeID(posObj) == AXValueGetTypeID() else {
            return "0,0"
        }
        var pt = CGPoint.zero
        guard AXValueGetValue(unsafeBitCast(posObj, to: AXValue.self), .cgPoint, &pt) else {
            return "0,0"
        }
        return "\(Int(pt.x / 32)),\(Int(pt.y / 32))"
    }
}
