import ApplicationServices
import Carbon
import Cocoa

/// Reads currently selected text from any macOS application (including WeChat, Chrome, PDFs, Electron):
/// 1. Tries Accessibility `kAXSelectedTextAttribute` first (0ms, never touches clipboard).
/// 2. Aborts immediately (no clipboard fallback!) if a password/secure field is focused.
/// 3. Falls back to lossless Cmd+C copy + immediate full clipboard restoration for custom-rendered views like WeChat.
@MainActor
public enum SelectionReader {
    private enum AXSelectionOutcome: Sendable {
        case text(String)
        case blockedSecureField
        case unavailable
    }

    private static var isReadingViaClipboard = false

    public static func readSelectedText() async -> String? {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let myBundleID = Bundle.main.bundleIdentifier

        // 1. Direct Accessibility selection read off the Main Thread with strict 150ms timeout
        if let frontApp, frontApp.bundleIdentifier != myBundleID {
            let outcome = await Task.detached(priority: .userInitiated) {
                readSelectedTextViaAX(app: frontApp)
            }.value
            switch outcome {
            case .text(let axText):
                return axText
            case .blockedSecureField:
                // Never fall back to Cmd+C on password fields!
                return nil
            case .unavailable:
                break
            }
        }

        // 2. Fallback: lossless Cmd+C copy + restore original clipboard
        return await readSelectedTextViaClipboardFallback()
    }

    nonisolated private static func readSelectedTextViaAX(app: NSRunningApplication) -> AXSelectionOutcome {
        guard AccessibilityPermission.isTrusted else { return .unavailable }

        let targetPID = app.processIdentifier
        let axApp = AXUIElementCreateApplication(targetPID)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        AXSafeHelper.enableManualAccessibilityOnceIfNeeded(
            pid: targetPID,
            bundleID: app.bundleIdentifier ?? "",
            axApp: axApp
        )

        var focusedVal: CFTypeRef?
        var targetElement: AXUIElement?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedVal) == .success,
           let obj = focusedVal,
           CFGetTypeID(obj) == AXUIElementGetTypeID() {
            targetElement = unsafeBitCast(obj, to: AXUIElement.self)
        } else {
            let systemWide = AXUIElementCreateSystemWide()
            AXSafeHelper.configureTimeouts(for: systemWide, seconds: 0.15)
            var sysVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &sysVal) == .success,
               let obj = sysVal,
               CFGetTypeID(obj) == AXUIElementGetTypeID() {
                let candidate = unsafeBitCast(obj, to: AXUIElement.self)
                var elemPID: pid_t = 0
                if AXUIElementGetPid(candidate, &elemPID) == .success, elemPID == targetPID {
                    targetElement = candidate
                }
            }
        }

        guard let element = targetElement else { return .unavailable }
        AXSafeHelper.configureTimeouts(for: element, seconds: 0.15)

        // Never read selected text from secure password fields (check element + ancestors)
        if InputFocusMonitor.isSecureElementOrAncestor(element) {
            return .blockedSecureField
        }

        var selectedVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedVal) == .success,
           let raw = selectedVal as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return .text(trimmed)
            }
        }
        return .unavailable
    }

    private static func readSelectedTextViaClipboardFallback() async -> String? {
        guard AccessibilityPermission.isTrusted else { return nil }
        guard !isReadingViaClipboard else { return nil }
        isReadingViaClipboard = true
        defer { isReadingViaClipboard = false }

        let pasteboard = NSPasteboard.general
        let txID = ClipboardTransactionManager.shared.beginTemporaryTransaction()

        pasteboard.clearContents()
        let beforeCount = pasteboard.changeCount

        postTaggedCmdC()

        // Poll briefly (up to ~140ms) for the target app to populate the pasteboard
        var copiedText: String?
        for _ in 0..<7 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if pasteboard.changeCount != beforeCount {
                copiedText = pasteboard.string(forType: .string)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        let afterCopyCount = pasteboard.changeCount
        ClipboardTransactionManager.shared.finishImmediately(
            transactionID: txID,
            expectedChangeCount: afterCopyCount
        )

        guard let text = copiedText, !text.isEmpty else { return nil }
        return text
    }

    private static func postTaggedCmdC() {
        // Use .privateState so ⌘ flag can never stick in global HID state
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: TypingInterceptTap.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: TypingInterceptTap.syntheticEventTag)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }
}
