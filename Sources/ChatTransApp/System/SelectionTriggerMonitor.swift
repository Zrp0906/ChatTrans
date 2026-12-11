import ApplicationServices
import Cocoa
import TransCore

/// Detects mouse drag-selection or double/triple-click selection on read-only text (including WeChat message history)
/// and temporarily arms `Enter` to translate the selection without ever interfering with normal Enter in input boxes.
@MainActor
public final class SelectionTriggerMonitor {
    public var onSelectionEnterArmedChanged: ((Bool) -> Void)?

    private var isRunning = false
    private var isArmed = false
    private var mouseDownMonitor: Any?
    private var mouseUpMonitor: Any?
    private var appSwitchObserver: NSObjectProtocol?
    private var mouseDownPoint: NSPoint?
    private var disarmWorkItem: DispatchWorkItem?
    private var evaluateWorkItem: DispatchWorkItem?
    private var evalTask: Task<Void, Never>?
    private var evalGeneration: UInt64 = 0

    /// System/file-manager apps where bare Enter performs core OS actions (e.g. Finder file rename) and should not be hijacked.
    nonisolated private static let excludedBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.Spotlight",
        "com.apple.systempreferences",
        "com.apple.SystemSettings"
    ]

    /// UI chrome roles where a mouse drag/double-click is a control interaction rather than text selection.
    nonisolated private static let nonSelectionChromeRoles: Set<String> = [
        "AXSecureTextField",
        "AXButton", "AXToolbar", "AXScrollBar", "AXTitleBar", "AXSplitGroup",
        "AXTabGroup", "AXOutline", "AXTable", "AXList", "AXSlider",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenu"
    ]

    public init() {}

    deinit {
        if let m = mouseDownMonitor { NSEvent.removeMonitor(m) }
        if let m = mouseUpMonitor { NSEvent.removeMonitor(m) }
        if let o = appSwitchObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        disarmWorkItem?.cancel()
        evaluateWorkItem?.cancel()
        evalTask?.cancel()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            guard let self else { return }
            self.mouseDownPoint = NSEvent.mouseLocation
            if self.isArmed || self.evaluateWorkItem != nil || self.evalTask != nil {
                self.disarmNow()
            }
        }

        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            let clickCount = event.clickCount
            let upPoint = NSEvent.mouseLocation
            self?.handleMouseUp(at: upPoint, clickCount: clickCount)
        }

        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.disarmNow()
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        disarmNow()

        if let m = mouseDownMonitor {
            NSEvent.removeMonitor(m)
            mouseDownMonitor = nil
        }
        if let m = mouseUpMonitor {
            NSEvent.removeMonitor(m)
            mouseUpMonitor = nil
        }
        if let o = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            appSwitchObserver = nil
        }
    }

    public func disarmNow() {
        evalGeneration &+= 1
        evaluateWorkItem?.cancel()
        evaluateWorkItem = nil
        evalTask?.cancel()
        evalTask = nil
        disarmWorkItem?.cancel()
        disarmWorkItem = nil
        if isArmed {
            isArmed = false
            onSelectionEnterArmedChanged?(false)
        }
    }

    private func handleMouseUp(at upPoint: NSPoint, clickCount: Int) {
        guard isRunning else { return }
        let downPoint = mouseDownPoint
        mouseDownPoint = nil

        guard let front = NSWorkspace.shared.frontmostApplication,
              let bundleID = front.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier,
              !Self.excludedBundleIDs.contains(bundleID) else {
            return
        }

        let dragDist: CGFloat
        if let downPoint {
            dragDist = hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y)
        } else {
            dragDist = 0
        }

        // Only consider genuine drag-selection (>= 8pt) or double/triple click word/line selection
        guard dragDist >= 8.0 || clickCount >= 2 else {
            return
        }

        evaluateWorkItem?.cancel()
        evalTask?.cancel()
        evalTask = nil
        evalGeneration &+= 1
        let gen = evalGeneration
        let targetPID = front.processIdentifier
        let primaryHeight = CaretLocator.resolvePrimaryScreenHeight()
        let startPt = downPoint ?? upPoint

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.evalTask = Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.evalGeneration == gen else { return }
                guard let currentFront = NSWorkspace.shared.frontmostApplication,
                      currentFront.processIdentifier == targetPID else {
                    return
                }

                let shouldArm = await Task.detached(priority: .utility) {
                    Self.shouldArmEnterForSelection(
                        in: currentFront,
                        mouseDownAppKitPoint: startPt,
                        mouseUpAppKitPoint: upPoint,
                        primaryScreenHeight: primaryHeight
                    )
                }.value

                guard !Task.isCancelled,
                      self.isRunning,
                      self.evalGeneration == gen,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
                    return
                }
                if shouldArm {
                    self.armTemporarily()
                }
            }
        }
        evaluateWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.055, execute: work)
    }

    /// Runs off the Main Thread with strict 150ms AX timeouts so a busy app never blocks UI or input.
    nonisolated private static func shouldArmEnterForSelection(
        in app: NSRunningApplication,
        mouseDownAppKitPoint: NSPoint,
        mouseUpAppKitPoint: NSPoint,
        primaryScreenHeight: CGFloat
    ) -> Bool {
        guard AccessibilityPermission.isTrusted else { return false }

        // Never arm Enter-to-translate on password/secure fields in ANY application
        if InputFocusMonitor.isSecureElementFocused(in: app) {
            return false
        }

        let bundleID = app.bundleIdentifier ?? ""
        let winAppKit = focusedWindowAppKitFrame(for: app, primaryScreenHeight: primaryScreenHeight)

        // Ignore titlebar drags (window moving) and rightmost scrollbar drags across all apps!
        if let winAppKit {
            let titlebarMinY = winAppKit.maxY - 38
            let scrollbarMinX = winAppKit.maxX - 18
            if mouseDownAppKitPoint.y >= titlebarMinY || mouseUpAppKitPoint.y >= titlebarMinY {
                return false
            }
            if mouseDownAppKitPoint.x >= scrollbarMinX && mouseUpAppKitPoint.x >= scrollbarMinX {
                return false
            }
        }

        if InputFocusMonitor.customCanvasChatBundleIDs.contains(bundleID) {
            if let winAppKit {
                let composerTopY = winAppKit.minY + 155
                let headerBottomY = winAppKit.maxY - 54
                let sidebarRightX = (winAppKit.width > 640) ? (winAppKit.minX + 195) : winAppKit.minX
                let inMessagePane =
                    mouseUpAppKitPoint.y > composerTopY &&
                    mouseUpAppKitPoint.y < headerBottomY &&
                    mouseUpAppKitPoint.x > sidebarRightX &&
                    winAppKit.contains(mouseUpAppKitPoint)
                return inMessagePane
            }
            return true
        }

        // Reject editable inputs and interactive chrome controls (buttons, sidebars, tables, toolbars)
        if InputFocusMonitor.isStandardEditableFocused(in: app) {
            return false
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        var focusedVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedVal) == .success,
           let obj = focusedVal,
           CFGetTypeID(obj) == AXUIElementGetTypeID() {
            let elem = unsafeBitCast(obj, to: AXUIElement.self)
            AXSafeHelper.configureTimeouts(for: elem, seconds: 0.15)
            var roleVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleVal) == .success,
               let role = roleVal as? String,
               nonSelectionChromeRoles.contains(role) {
                return false
            }
        }

        return true
    }

    private func armTemporarily() {
        disarmWorkItem?.cancel()
        isArmed = true
        onSelectionEnterArmedChanged?(true)

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isArmed = false
            self.onSelectionEnterArmedChanged?(false)
        }
        disarmWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: item)
    }

    nonisolated private static func focusedWindowAppKitFrame(
        for app: NSRunningApplication,
        primaryScreenHeight: CGFloat
    ) -> NSRect? {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              let winObj = winVal,
              CFGetTypeID(winObj) == AXUIElementGetTypeID() else {
            return nil
        }
        let win = unsafeBitCast(winObj, to: AXUIElement.self)
        AXSafeHelper.configureTimeouts(for: win, seconds: 0.15)
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let pObj = posVal, let sObj = sizeVal,
              CFGetTypeID(pObj) == AXValueGetTypeID(),
              CFGetTypeID(sObj) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(pObj, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(sObj, to: AXValue.self), .cgSize, &size) else {
            return nil
        }
        let appKitY = primaryScreenHeight - (origin.y + size.height)
        return NSRect(x: origin.x, y: appKitY, width: size.width, height: size.height)
    }
}
