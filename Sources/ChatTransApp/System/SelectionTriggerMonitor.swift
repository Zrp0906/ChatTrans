import ApplicationServices
import Cocoa
import TransCore

/// Detects mouse drag-selection or double/triple-click selection on read-only text (including WeChat message history)
/// and temporarily arms `Enter` to translate the selection without ever interfering with normal Enter in input boxes.
@MainActor
public final class SelectionTriggerMonitor {
    public var onSelectionEnterArmedChanged: ((Bool) -> Void)?

    private var isRunning = false
    private var mouseDownMonitor: Any?
    private var mouseUpMonitor: Any?
    private var appSwitchObserver: NSObjectProtocol?
    private var mouseDownPoint: NSPoint?
    private var disarmWorkItem: DispatchWorkItem?

    public init() {}

    deinit {
        if let m = mouseDownMonitor { NSEvent.removeMonitor(m) }
        if let m = mouseUpMonitor { NSEvent.removeMonitor(m) }
        if let o = appSwitchObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        disarmWorkItem?.cancel()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mouseDownPoint = NSEvent.mouseLocation
                self.disarmNow()
            }
        }

        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            let clickCount = event.clickCount
            let upPoint = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleMouseUp(at: upPoint, clickCount: clickCount)
            }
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
        disarmWorkItem?.cancel()
        disarmWorkItem = nil
        onSelectionEnterArmedChanged?(false)
    }

    private func handleMouseUp(at upPoint: NSPoint, clickCount: Int) {
        guard isRunning else { return }
        let downPoint = mouseDownPoint
        mouseDownPoint = nil

        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != Bundle.main.bundleIdentifier else {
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

        let primaryHeight = CaretLocator.resolvePrimaryScreenHeight()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 55_000_000)
            guard let self, self.isRunning else { return }
            guard let currentFront = NSWorkspace.shared.frontmostApplication,
                  currentFront.processIdentifier == front.processIdentifier else {
                return
            }

            let shouldArm = await Task.detached(priority: .utility) {
                Self.shouldArmEnterForSelection(
                    in: currentFront,
                    mouseUpAppKitPoint: upPoint,
                    primaryScreenHeight: primaryHeight
                )
            }.value

            guard self.isRunning else { return }
            if shouldArm {
                self.armTemporarily()
            }
        }
    }

    /// Runs off the Main Thread with strict 150ms AX timeouts so a busy app never blocks UI or input.
    nonisolated private static func shouldArmEnterForSelection(
        in app: NSRunningApplication,
        mouseUpAppKitPoint: NSPoint,
        primaryScreenHeight: CGFloat
    ) -> Bool {
        guard AccessibilityPermission.isTrusted else { return false }
        let bundleID = app.bundleIdentifier ?? ""

        if InputFocusMonitor.customCanvasChatBundleIDs.contains(bundleID) {
            if let winAppKit = focusedWindowAppKitFrame(for: app, primaryScreenHeight: primaryScreenHeight) {
                let composerTopY = winAppKit.minY + 155
                return mouseUpAppKitPoint.y > composerTopY && winAppKit.contains(mouseUpAppKitPoint)
            }
            return true
        }

        return !InputFocusMonitor.isStandardEditableFocused(in: app)
    }

    private func armTemporarily() {
        disarmWorkItem?.cancel()
        onSelectionEnterArmedChanged?(true)

        let item = DispatchWorkItem { [weak self] in
            self?.onSelectionEnterArmedChanged?(false)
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
