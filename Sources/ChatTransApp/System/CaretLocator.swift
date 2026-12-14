import ApplicationServices
import Cocoa

public enum AccessibilityPermission {
    public static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Triggers the macOS System Settings Accessibility prompt.
    @discardableResult
    public static func requestPrompt() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Thread-safe helper that applies strict AX IPC timeouts (0.12s) and optionally sets `AXManualAccessibility`
/// at most once per non-Apple PID (lightweight Electron caret/secure-field exposure).
/// NEVER sets `AXEnhancedUserInterface` (zero Chrome Blink AX bloat, zero macOS window/Spaces lag).
enum AXSafeHelper {
    private static let lock = NSLock()
    private static var attemptedPIDs = Set<pid_t>()

    static func configureTimeouts(for element: AXUIElement, seconds: Float = 0.12) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    /// Tries Electron's `AXManualAccessibility = true` at most once per non-Apple PID.
    /// Native apps and Chrome immediately return `.attributeUnsupported` and are cached with zero future IPC.
    static func enableManualAccessibilityOnceIfNeeded(pid: pid_t, bundleID: String, axApp: AXUIElement) {
        if bundleID.hasPrefix("com.apple.") {
            return
        }

        lock.lock()
        let alreadyDone = !attemptedPIDs.insert(pid).inserted
        if attemptedPIDs.count > 128 {
            attemptedPIDs.removeAll()
            attemptedPIDs.insert(pid)
        }
        lock.unlock()

        if !alreadyDone {
            _ = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }
}

/// Locates the active text caret or input box via Accessibility before our staging panel takes focus.
public enum CaretLocator {
    public enum AnchorSource: Sendable {
        case exactCaret
        case focusedInputBox
        case recentClick
        case focusedWindow
        case mouseFallback
    }

    public struct Anchor: Sendable {
        /// Anchor rectangle in AppKit global screen coordinates (origin at bottom-left of primary screen).
        public let rect: NSRect
        public let source: AnchorSource
    }

    /// Coarse container roles whose bounding boxes represent a whole window/webpage rather than a text input.
    private static let coarseContainerRoles: Set<String> = [
        "AXWindow", "AXApplication", "AXWebArea", "AXScrollArea",
        "AXSplitGroup", "AXTabGroup", "AXToolbar", "AXSheet"
    ]

    /// Attempts to resolve a **precise** caret or small focused input box rect via Accessibility.
    /// Returns `nil` when the app exposes only a whole window/webpage or no AX focus (so callers can
    /// fall back cleanly to the user's exact recent mouse click position right inside the input box).
    public static func locatePreciseInputAnchor(
        frontmostApp: NSRunningApplication,
        primaryScreenHeight: CGFloat,
        preResolvedFocusedElement: AXUIElement?,
        focusedRole: String
    ) -> Anchor? {
        guard AccessibilityPermission.isTrusted, let focusedElement = preResolvedFocusedElement else {
            return nil
        }

        if let caretQuartz = readExactCaretBounds(from: focusedElement) {
            return Anchor(rect: quartzToAppKit(caretQuartz, primaryHeight: primaryScreenHeight), source: .exactCaret)
        }

        guard !coarseContainerRoles.contains(focusedRole) else {
            return nil
        }

        let bundleID = frontmostApp.bundleIdentifier ?? ""
        let isCustomCanvasChat = InputFocusMonitor.customCanvasChatBundleIDs.contains(bundleID)

        if let elemQuartz = readElementFrame(from: focusedElement),
           elemQuartz.width >= 24, elemQuartz.height >= 12, elemQuartz.height <= 260 {
            let isTooWideContainer = isCustomCanvasChat && elemQuartz.width > 640
            if !isTooWideContainer {
                return Anchor(rect: quartzToAppKit(elemQuartz, primaryHeight: primaryScreenHeight), source: .focusedInputBox)
            }
        }

        return nil
    }

    /// MUST be called BEFORE activating our own app so the target app still owns focus.
    /// Uses a strict 120ms AX IPC timeout so a busy external app can never stall ChatTrans.
    public static func locateActiveInput(
        frontmostApp: NSRunningApplication? = nil,
        primaryScreenHeight: CGFloat? = nil,
        preResolvedAppElement: AXUIElement? = nil,
        preResolvedFocusedElement: AXUIElement? = nil
    ) -> Anchor {
        let app = frontmostApp ?? NSWorkspace.shared.frontmostApplication
        let bundleID = app?.bundleIdentifier ?? ""
        let isCustomCanvasChat = InputFocusMonitor.customCanvasChatBundleIDs.contains(bundleID)
        let primaryHeight = primaryScreenHeight ?? resolvePrimaryScreenHeight()

        if AccessibilityPermission.isTrusted {
            let appElement: AXUIElement?
            if let preResolvedAppElement {
                appElement = preResolvedAppElement
            } else if let pid = app?.processIdentifier {
                let elem = AXUIElementCreateApplication(pid)
                AXSafeHelper.configureTimeouts(for: elem, seconds: 0.12)
                AXSafeHelper.enableManualAccessibilityOnceIfNeeded(pid: pid, bundleID: bundleID, axApp: elem)
                appElement = elem
            } else {
                let systemWide = AXUIElementCreateSystemWide()
                AXSafeHelper.configureTimeouts(for: systemWide, seconds: 0.12)
                var appValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appValue) == .success,
                   let appObj = appValue,
                   CFGetTypeID(appObj) == AXUIElementGetTypeID() {
                    let elem = unsafeBitCast(appObj, to: AXUIElement.self)
                    AXSafeHelper.configureTimeouts(for: elem, seconds: 0.12)
                    appElement = elem
                } else {
                    appElement = nil
                }
            }

            if let appElement {
                // 1. Inspect focused UI element (reuse pre-resolved element when available to cut AX IPC)
                let focusedElement: AXUIElement?
                if let preResolvedFocusedElement {
                    focusedElement = preResolvedFocusedElement
                } else {
                    var focusedValue: CFTypeRef?
                    if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
                       let elemObj = focusedValue,
                       CFGetTypeID(elemObj) == AXUIElementGetTypeID() {
                        let elem = unsafeBitCast(elemObj, to: AXUIElement.self)
                        AXSafeHelper.configureTimeouts(for: elem, seconds: 0.12)
                        focusedElement = elem
                    } else {
                        focusedElement = nil
                    }
                }

                if let focusedElement {
                    var roleVal: CFTypeRef?
                    let focusedRole = (AXUIElementCopyAttributeValue(focusedElement, kAXRoleAttribute as CFString, &roleVal) == .success)
                        ? (roleVal as? String ?? "")
                        : ""
                    if let app, let precise = locatePreciseInputAnchor(
                        frontmostApp: app,
                        primaryScreenHeight: primaryHeight,
                        preResolvedFocusedElement: focusedElement,
                        focusedRole: focusedRole
                    ) {
                        return precise
                    }
                }

                // 2. Fallback to focused chat window (right-pane bottom composer for split-pane apps like WeChat)
                var windowValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowValue) == .success,
                   let winObj = windowValue,
                   CFGetTypeID(winObj) == AXUIElementGetTypeID() {
                    let windowElement = unsafeBitCast(winObj, to: AXUIElement.self)
                    AXSafeHelper.configureTimeouts(for: windowElement, seconds: 0.15)
                    if let winQuartz = readElementFrame(from: windowElement),
                       winQuartz.width >= 100, winQuartz.height >= 100 {
                        let synthQuartz: CGRect
                        if isCustomCanvasChat && winQuartz.width > 640 {
                            let sidebarWidth = min(310, winQuartz.width * 0.34)
                            let paneMinX = winQuartz.minX + sidebarWidth
                            let paneWidth = winQuartz.width - sidebarWidth
                            let synthWidth = min(paneWidth - 28, 450)
                            synthQuartz = CGRect(
                                x: paneMinX + (paneWidth - synthWidth) / 2,
                                y: winQuartz.maxY - 145,
                                width: synthWidth,
                                height: 36
                            )
                        } else {
                            let synthWidth = min(winQuartz.width - 40, 440)
                            let bottomOffset: CGFloat = isCustomCanvasChat ? 140 : 90
                            synthQuartz = CGRect(
                                x: winQuartz.midX - synthWidth / 2,
                                y: winQuartz.maxY - bottomOffset,
                                width: synthWidth,
                                height: 36
                            )
                        }
                        return Anchor(rect: quartzToAppKit(synthQuartz, primaryHeight: primaryHeight), source: .focusedWindow)
                    }
                }
            }
        }

        // 3. Final fallback: near mouse pointer
        let mouse = NSEvent.mouseLocation
        return Anchor(rect: NSRect(x: mouse.x - 20, y: mouse.y - 10, width: 40, height: 24), source: .mouseFallback)
    }

    /// Compute the optimal panel frame placed just above `anchor.rect`, flipping below if near top edge,
    /// and clamped safely inside the containing screen's visible frame.
    public static func panelFrame(for size: NSSize, anchor: Anchor) -> NSRect {
        let screen = screenContaining(rect: anchor.rect) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 12, dy: 12)

        let gap: CGFloat = 10

        let idealX: CGFloat
        if anchor.source == .exactCaret {
            idealX = anchor.rect.minX - 16
        } else {
            idealX = anchor.rect.midX - size.width / 2
        }

        let aboveY = anchor.rect.maxY + gap
        let belowY = anchor.rect.minY - size.height - gap

        let chosenY: CGFloat
        if aboveY + size.height <= visible.maxY {
            chosenY = aboveY
        } else if belowY >= visible.minY {
            chosenY = belowY
        } else {
            chosenY = max(visible.minY, min(aboveY, visible.maxY - size.height))
        }

        let clampedX = max(visible.minX, min(idealX, visible.maxX - size.width))
        return NSRect(x: round(clampedX), y: round(chosenY), width: size.width, height: size.height)
    }

    // MARK: - Accessibility Helpers

    private static func readExactCaretBounds(from element: AXUIElement) -> CGRect? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeObj = rangeValue,
              CFGetTypeID(rangeObj) == AXValueGetTypeID() else {
            return nil
        }

        let axRange = unsafeBitCast(rangeObj, to: AXValue.self)
        if let rect = queryBounds(for: axRange, on: element), isValidCaretRect(rect) {
            return rect
        }

        var cfRange = CFRange(location: 0, length: 0)
        if AXValueGetValue(axRange, .cfRange, &cfRange), cfRange.length == 0, cfRange.location > 0 {
            var prevRange = CFRange(location: cfRange.location - 1, length: 1)
            if let prevAX = AXValueCreate(.cfRange, &prevRange),
               let rect = queryBounds(for: prevAX, on: element),
               isValidCaretRect(rect) {
                return CGRect(x: rect.maxX, y: rect.minY, width: 2, height: rect.height)
            }
        }
        return nil
    }

    private static func queryBounds(for axRange: AXValue, on element: AXUIElement) -> CGRect? {
        var boundsValue: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            axRange,
            &boundsValue
        )
        guard status == .success,
              let boundsObj = boundsValue,
              CFGetTypeID(boundsObj) == AXValueGetTypeID() else {
            return nil
        }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeBitCast(boundsObj, to: AXValue.self), .cgRect, &rect) else {
            return nil
        }
        return rect
    }

    private static func isValidCaretRect(_ rect: CGRect) -> Bool {
        guard rect.height > 4 && rect.height < 200 else { return false }
        if rect.origin == .zero && rect.size == .zero { return false }
        return true
    }

    private static func readElementFrame(from element: AXUIElement) -> CGRect? {
        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posObj = posValue, let sizeObj = sizeValue,
              CFGetTypeID(posObj) == AXValueGetTypeID(),
              CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(posObj, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(sizeObj, to: AXValue.self), .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    static func resolvePrimaryScreenHeight() -> CGFloat {
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        return primaryScreen?.frame.height ?? 900
    }

    private static func quartzToAppKit(_ quartz: CGRect, primaryHeight: CGFloat) -> NSRect {
        let appKitY = primaryHeight - (quartz.origin.y + quartz.size.height)
        return NSRect(x: quartz.origin.x, y: appKitY, width: quartz.size.width, height: quartz.size.height)
    }

    private static func screenContaining(rect: NSRect) -> NSScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        if let exact = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return exact
        }
        return NSScreen.screens.first(where: { $0.frame.intersects(rect) })
    }
}
