import ApplicationServices
import Carbon
import Cocoa
import TransCore

/// Snapshot of an active external target application ready for universal typing staging.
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

/// Universal, zero-polling typing readiness & anchor tracker.
///
/// DESIGN:
/// - **Universal by default**: Whenever Translation Mode is ON and an external non-security app is frontmost,
///   typing interception arms immediately (0ms) — works in Google Search (Chrome/Safari/Arc/Edge/Firefox),
///   Antigravity, Electron, WeChat, QQ, Terminal, custom webviews, and any other macOS app without relying on
///   fragile per-app AX role whitelists.
/// - **Deny-only safety**: Automatically disarms for ChatTrans's own windows, system security/password apps,
///   macOS `IsSecureEventInputEnabled()`, and AX-detected `AXSecureTextField` password inputs.
/// - **Zero idle CPU**: No background polling timers, no `AXObserver`, and no `AXEnhancedUserInterface` bloat.
/// - **Best-effort follow positioning**: Exact AX caret -> small AX input box -> exact last mouse click -> mouse cursor.
@MainActor
public final class InputFocusMonitor {
    public private(set) var currentInput: FocusedInputInfo?
    public var onInputFocusChanged: ((FocusedInputInfo?) -> Void)?
    /// Optional guard returning true while ChatTrans's own UI is active/injecting so background work is skipped.
    public var shouldPauseEvaluation: (() -> Bool)?
    /// Fires only when `AccessibilityPermission.isTrusted` transitions so UI can surface stale TCC trust cleanly.
    public var onAccessibilityTrustChanged: ((Bool) -> Void)?

    private struct ClickAnchor {
        let pid: pid_t
        let point: NSPoint
        let timestamp: CFAbsoluteTime
    }

    private struct CachedAXAnchor {
        let pid: pid_t
        let anchor: CaretLocator.Anchor
        let timestamp: CFAbsoluteTime
    }

    private struct AXProbeResult: @unchecked Sendable {
        let isAXTrusted: Bool
        let isSecureField: Bool
        let preciseAnchor: CaretLocator.Anchor?
    }

    /// System security dialogs and password managers where typing interception must stay disarmed.
    nonisolated public static let excludedSecurityBundleIDs: Set<String> = [
        "com.apple.loginwindow",
        "com.apple.SecurityAgent",
        "com.apple.ScreenSaver.Engine",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "org.keepassxc.keepassxc"
    ]

    /// Chat apps with custom Qt / canvas composers (referenced by `CaretLocator` and `SelectionTriggerMonitor`).
    nonisolated public static let customCanvasChatBundleIDs: Set<String> = [
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.tencent.WeWorkMac"
    ]

    private let axQueue = DispatchQueue(label: "com.chattrans.ax-focus", qos: .utility)
    private var isRunning = false
    private var isSystemAsleep = false
    private var isProbingAX = false
    private var needsAnotherProbe = false
    private var probeGeneration: UInt64 = 0
    private var lastObservedAXTrusted: Bool?
    private var secureBlockedPID: pid_t?

    private var mouseDownPoint: NSPoint?
    private var lastClick: ClickAnchor?
    private var cachedAXAnchor: CachedAXAnchor?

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
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        isSystemAsleep = false

        let wsCenter = NSWorkspace.shared.notificationCenter

        // 1. App activation changes: immediately arm for external non-security apps, then probe AX in background
        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isSystemAsleep else { return }
                self.probeGeneration &+= 1
                self.secureBlockedPID = nil
                self.cachedAXAnchor = nil
                self.armImmediatelyForFrontmostApp()
                self.scheduleDebouncedEvaluation(delay: 0.045)
            }
        })

        // 2. Sleep / display off / session switch -> pause immediately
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
                    self.probeGeneration &+= 1
                    self.debounceWorkItem?.cancel()
                    self.debounceWorkItem = nil
                    self.currentInput = nil
                    self.onInputFocusChanged?(nil)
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
                    guard let self, self.isRunning else { return }
                    self.isSystemAsleep = false
                    self.secureBlockedPID = nil
                    self.armImmediatelyForFrontmostApp()
                    self.scheduleDebouncedEvaluation(delay: 0.12)
                }
            })
        }

        // 3. Track normal left clicks for universal follow-the-click positioning + async secure-field check (zero idle CPU)
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return }
            let loc = NSEvent.mouseLocation
            if event.type == .leftMouseDown {
                self.mouseDownPoint = loc
                return
            }
            let down = self.mouseDownPoint
            self.mouseDownPoint = nil
            self.handleLeftMouseUp(at: loc, downPoint: down)
        }

        evaluateNow()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        isSystemAsleep = false
        isProbingAX = false
        needsAnotherProbe = false
        probeGeneration &+= 1
        secureBlockedPID = nil
        cachedAXAnchor = nil
        lastClick = nil
        mouseDownPoint = nil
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
        onInputFocusChanged?(nil)
    }

    /// Lightweight debounced background AX probe (for secure-field safety & exact caret positioning).
    public func scheduleDebouncedEvaluation(delay: TimeInterval = 0.05) {
        guard isRunning, !isSystemAsleep else { return }
        if shouldPauseEvaluation?() == true { return }
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.evaluateNow()
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Immediately synchronizes armed readiness for the active app and triggers a lightweight background AX probe
    /// (solely to block `AXSecureTextField` password fields and capture exact caret/input bounds when available).
    public func evaluateNow() {
        guard isRunning, !isSystemAsleep else { return }
        if shouldPauseEvaluation?() == true { return }

        guard let front = armImmediatelyForFrontmostApp() else {
            return
        }

        if isProbingAX {
            needsAnotherProbe = true
            return
        }
        isProbingAX = true
        needsAnotherProbe = false
        let gen = probeGeneration
        let frontPID = front.processIdentifier
        let primaryHeight = CaretLocator.resolvePrimaryScreenHeight()
        let myBundleID = Bundle.main.bundleIdentifier

        axQueue.async { [weak self] in
            let result = Self.probeAXSync(
                frontmostApp: front,
                myBundleID: myBundleID,
                primaryScreenHeight: primaryHeight
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isProbingAX = false
                guard self.isRunning, !self.isSystemAsleep else { return }

                if self.lastObservedAXTrusted != result.isAXTrusted {
                    self.lastObservedAXTrusted = result.isAXTrusted
                    self.onAccessibilityTrustChanged?(result.isAXTrusted)
                }

                let stillSameFrontApp =
                    self.probeGeneration == gen &&
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID

                if stillSameFrontApp && self.shouldPauseEvaluation?() != true {
                    if !result.isAXTrusted || result.isSecureField || IsSecureEventInputEnabled() {
                        if result.isSecureField {
                            self.secureBlockedPID = frontPID
                        }
                        self.cachedAXAnchor = nil
                        self.currentInput = nil
                        self.onInputFocusChanged?(nil)
                    } else {
                        if self.secureBlockedPID == frontPID {
                            self.secureBlockedPID = nil
                        }
                        if let precise = result.preciseAnchor {
                            self.cachedAXAnchor = CachedAXAnchor(
                                pid: frontPID,
                                anchor: precise,
                                timestamp: CFAbsoluteTimeGetCurrent()
                            )
                        }
                        let anchor = self.resolveBestAnchor(for: front)
                        let info = FocusedInputInfo(app: front, anchor: anchor, fingerprint: "\(frontPID)")
                        self.currentInput = info
                        self.onInputFocusChanged?(info)
                    }
                }

                if self.needsAnotherProbe || !stillSameFrontApp {
                    self.needsAnotherProbe = false
                    self.evaluateNow()
                }
            }
        }
    }

    /// Resolves the best screen anchor instantaneously with zero Main Thread AX IPC:
    /// 1. Fresh exact AX caret / small input box (when obtained at or after the last click)
    /// 2. Exact last left-click position inside this app (follows wherever you clicked — Chrome, WeChat, custom apps!)
    /// 3. Cached AX anchor or current mouse pointer fallback
    public func resolveBestAnchor(for app: NSRunningApplication?) -> CaretLocator.Anchor {
        let now = CFAbsoluteTimeGetCurrent()
        let pid = app?.processIdentifier

        let matchingAX = (pid != nil && cachedAXAnchor?.pid == pid) ? cachedAXAnchor : nil
        let matchingClick: ClickAnchor?
        if let pid, let click = lastClick, click.pid == pid, (now - click.timestamp) < 120.0 {
            matchingClick = click
        } else {
            matchingClick = nil
        }

        // Prefer precise AX caret/input box whenever it is fresher than (or absent of) a mouse click
        if let ax = matchingAX {
            if let click = matchingClick {
                if ax.timestamp >= click.timestamp {
                    return ax.anchor
                }
            } else {
                return ax.anchor
            }
        }

        if let click = matchingClick {
            return CaretLocator.Anchor(
                rect: NSRect(x: click.point.x - 20, y: click.point.y - 12, width: 40, height: 24),
                source: .recentClick
            )
        }

        if let ax = matchingAX {
            return ax.anchor
        }

        let mouse = NSEvent.mouseLocation
        return CaretLocator.Anchor(
            rect: NSRect(x: mouse.x - 20, y: mouse.y - 12, width: 40, height: 24),
            source: .mouseFallback
        )
    }

    /// Fast synchronous check that arms immediately for any external non-security app (0ms latency).
    @discardableResult
    private func armImmediatelyForFrontmostApp() -> NSRunningApplication? {
        guard isRunning, !isSystemAsleep else { return nil }
        if shouldPauseEvaluation?() == true { return nil }

        let axTrusted = AccessibilityPermission.isTrusted
        if lastObservedAXTrusted != axTrusted {
            lastObservedAXTrusted = axTrusted
            onAccessibilityTrustChanged?(axTrusted)
        }
        guard axTrusted else {
            currentInput = nil
            onInputFocusChanged?(nil)
            return nil
        }

        guard let front = NSWorkspace.shared.frontmostApplication else {
            currentInput = nil
            onInputFocusChanged?(nil)
            return nil
        }
        let bundleID = front.bundleIdentifier ?? ""
        guard bundleID != Bundle.main.bundleIdentifier,
              !Self.excludedSecurityBundleIDs.contains(bundleID),
              !IsSecureEventInputEnabled() else {
            currentInput = nil
            onInputFocusChanged?(nil)
            return nil
        }

        if secureBlockedPID == front.processIdentifier {
            currentInput = nil
            onInputFocusChanged?(nil)
            return front
        }

        let anchor = resolveBestAnchor(for: front)
        let info = FocusedInputInfo(app: front, anchor: anchor, fingerprint: "\(front.processIdentifier)")
        currentInput = info
        onInputFocusChanged?(info)
        return front
    }

    private func handleLeftMouseUp(at upPoint: NSPoint, downPoint: NSPoint?) {
        guard isRunning, !isSystemAsleep, shouldPauseEvaluation?() != true else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              (front.bundleIdentifier ?? "") != Bundle.main.bundleIdentifier else {
            return
        }

        let dragDist: CGFloat
        if let downPoint {
            dragDist = hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y)
        } else {
            dragDist = 0
        }

        // Ignore drags (window move / text selection) and clicks on the top macOS menu bar
        let inMenuBar = NSScreen.screens.contains { screen in
            screen.frame.contains(upPoint) && upPoint.y >= screen.frame.maxY - 24
        }
        if dragDist <= 12.0 && !inMenuBar {
            lastClick = ClickAnchor(
                pid: front.processIdentifier,
                point: upPoint,
                timestamp: CFAbsoluteTimeGetCurrent()
            )
            // Drop previous AX anchor so clicking a new input (e.g. from Chrome Omnibox -> Google Search)
            // immediately anchors at the newly clicked spot instead of the old Omnibox!
            cachedAXAnchor = nil
        }

        // Clear any earlier secure-field block on click and re-verify in background
        secureBlockedPID = nil
        probeGeneration &+= 1
        armImmediatelyForFrontmostApp()
        scheduleDebouncedEvaluation(delay: 0.045)
    }

    // MARK: - Background AX Probe (Security & Exact Caret Only)

    nonisolated private static func probeAXSync(
        frontmostApp app: NSRunningApplication,
        myBundleID: String?,
        primaryScreenHeight: CGFloat
    ) -> AXProbeResult {
        guard AccessibilityPermission.isTrusted else {
            return AXProbeResult(isAXTrusted: false, isSecureField: false, preciseAnchor: nil)
        }
        guard app.bundleIdentifier != myBundleID else {
            return AXProbeResult(isAXTrusted: true, isSecureField: false, preciseAnchor: nil)
        }

        let bundleID = app.bundleIdentifier ?? ""
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.12)
        AXSafeHelper.enableManualAccessibilityOnceIfNeeded(
            pid: app.processIdentifier,
            bundleID: bundleID,
            axApp: axApp
        )

        guard let focused = readFocusedElement(from: axApp, expectedPID: app.processIdentifier) else {
            return AXProbeResult(isAXTrusted: true, isSecureField: false, preciseAnchor: nil)
        }

        if isSecureElementOrAncestor(focused.element, initialRole: focused.role) {
            return AXProbeResult(isAXTrusted: true, isSecureField: true, preciseAnchor: nil)
        }

        let preciseAnchor = CaretLocator.locatePreciseInputAnchor(
            frontmostApp: app,
            primaryScreenHeight: primaryScreenHeight,
            preResolvedFocusedElement: focused.element,
            focusedRole: focused.role
        )
        return AXProbeResult(isAXTrusted: true, isSecureField: false, preciseAnchor: preciseAnchor)
    }

    // MARK: - Shared AX Helpers (used by SelectionTriggerMonitor & SelectionReader)

    /// Returns true strictly when `app`'s focused element is a standard editable text input.
    /// Runs with a strict 120ms timeout; safe to call on a background queue.
    nonisolated public static func isStandardEditableFocused(in app: NSRunningApplication) -> Bool {
        guard AccessibilityPermission.isTrusted else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.12)
        AXSafeHelper.enableManualAccessibilityOnceIfNeeded(
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier ?? "",
            axApp: axApp
        )
        guard let focused = readFocusedElement(from: axApp, expectedPID: app.processIdentifier) else { return false }
        return isEditableElementOrAncestor(focused.element, initialRole: focused.role)
    }

    /// Returns true if `app`'s currently focused element (or up to 2 ancestor levels) is a password / secure field.
    nonisolated public static func isSecureElementFocused(in app: NSRunningApplication) -> Bool {
        guard AccessibilityPermission.isTrusted else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.12)
        guard let focused = readFocusedElement(from: axApp, expectedPID: app.processIdentifier) else { return false }
        return isSecureElementOrAncestor(focused.element, initialRole: focused.role)
    }

    /// Checks `element` and up to 2 ancestor levels for `AXSecureTextField`.
    nonisolated public static func isSecureElementOrAncestor(_ element: AXUIElement, initialRole: String? = nil) -> Bool {
        if isSecureField(element, role: initialRole) {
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
            AXSafeHelper.configureTimeouts(for: parent, seconds: 0.12)
            let pRole = readStringAttribute(kAXRoleAttribute as CFString, from: parent) ?? ""
            if pRole == "AXSecureTextField" {
                return true
            }
            if ancestorStopRoles.contains(pRole) {
                break
            }
            if readStringAttribute(kAXSubroleAttribute as CFString, from: parent) == "AXSecureTextField" {
                return true
            }
            current = parent
        }
        return false
    }

    // MARK: - Low-Level Accessibility Helpers

    nonisolated private static func readFocusedElement(
        from axApp: AXUIElement,
        expectedPID: pid_t
    ) -> (element: AXUIElement, role: String)? {
        var primaryCandidate: (element: AXUIElement, role: String)?

        var focusedValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
           let elemObj = focusedValue,
           CFGetTypeID(elemObj) == AXUIElementGetTypeID() {
            let elem = unsafeBitCast(elemObj, to: AXUIElement.self)
            AXSafeHelper.configureTimeouts(for: elem, seconds: 0.12)
            let role = readStringAttribute(kAXRoleAttribute as CFString, from: elem) ?? ""
            if role != "AXWindow" && role != "AXApplication" && role != "AXWebArea" {
                return (elem, role)
            }
            primaryCandidate = (elem, role)
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXSafeHelper.configureTimeouts(for: systemWide, seconds: 0.12)
        var sysFocused: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &sysFocused) == .success,
           let elemObj = sysFocused,
           CFGetTypeID(elemObj) == AXUIElementGetTypeID() {
            let elem = unsafeBitCast(elemObj, to: AXUIElement.self)
            var elemPID: pid_t = 0
            if AXUIElementGetPid(elem, &elemPID) == .success, elemPID == expectedPID {
                AXSafeHelper.configureTimeouts(for: elem, seconds: 0.12)
                let role = readStringAttribute(kAXRoleAttribute as CFString, from: elem) ?? ""
                if primaryCandidate == nil || (role != "AXWindow" && role != "AXApplication" && role != "AXWebArea") {
                    return (elem, role)
                }
            }
        }

        return primaryCandidate
    }

    nonisolated private static let editableRoles: Set<String> = [
        "AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"
    ]

    nonisolated private static let editableSubroles: Set<String> = [
        "AXContentEditable", "AXSearchField", "AXComboBox", "AXTextArea", "AXTextField"
    ]

    nonisolated private static let nonTextRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXScrollBar",
        "AXPopUpButton", "AXMenuButton", "AXStepper", "AXColorWell",
        "AXDisclosureTriangle", "AXIncrementor", "AXTabGroup", "AXList",
        "AXOutline", "AXTable", "AXMenu", "AXMenuItem", "AXToolbar",
        "AXImage", "AXLink", "AXWindow", "AXApplication"
    ]

    nonisolated private static let ancestorStopRoles: Set<String> = [
        "AXWebArea", "AXWindow", "AXApplication", "AXScrollArea",
        "AXSheet", "AXDrawer", "AXToolbar", "AXMenuBar",
        "AXSplitGroup", "AXTabGroup"
    ]

    nonisolated private static func isSecureField(_ element: AXUIElement, role: String? = nil) -> Bool {
        let resolvedRole = role ?? (readStringAttribute(kAXRoleAttribute as CFString, from: element) ?? "")
        if resolvedRole == "AXSecureTextField" {
            return true
        }
        return readStringAttribute(kAXSubroleAttribute as CFString, from: element) == "AXSecureTextField"
    }

    nonisolated private static func isEditableElementOrAncestor(_ element: AXUIElement, initialRole: String) -> Bool {
        let subrole = readStringAttribute(kAXSubroleAttribute as CFString, from: element) ?? ""
        if initialRole == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return false
        }
        if let enabled = readBoolAttribute(kAXEnabledAttribute as CFString, from: element), !enabled {
            return false
        }
        if nonTextRoles.contains(initialRole) {
            return false
        }
        if isDirectlyEditable(element, role: initialRole, subrole: subrole) {
            return true
        }
        if ancestorStopRoles.contains(initialRole) {
            return false
        }

        var current = element
        for _ in 0..<5 {
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parentObj = parentVal,
                  CFGetTypeID(parentObj) == AXUIElementGetTypeID() else {
                break
            }
            let parent = unsafeBitCast(parentObj, to: AXUIElement.self)
            AXSafeHelper.configureTimeouts(for: parent, seconds: 0.12)
            let pRole = readStringAttribute(kAXRoleAttribute as CFString, from: parent) ?? ""
            let pSubrole = readStringAttribute(kAXSubroleAttribute as CFString, from: parent) ?? ""
            if pRole == "AXSecureTextField" || pSubrole == "AXSecureTextField" {
                return false
            }
            if !nonTextRoles.contains(pRole), isDirectlyEditable(parent, role: pRole, subrole: pSubrole) {
                return true
            }
            if ancestorStopRoles.contains(pRole) {
                break
            }
            current = parent
        }
        return false
    }

    nonisolated private static func isDirectlyEditable(_ element: AXUIElement, role: String, subrole: String) -> Bool {
        if editableRoles.contains(role) || editableSubroles.contains(subrole) {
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
}
