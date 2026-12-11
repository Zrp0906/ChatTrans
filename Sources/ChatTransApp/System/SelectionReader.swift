import ApplicationServices
import Carbon
import Cocoa

/// Reads currently selected text from any macOS application (including WeChat, Chrome, PDFs, Electron):
/// 1. Tries Accessibility `kAXSelectedTextAttribute` first (0ms, never touches clipboard).
/// 2. Falls back to lossless Cmd+C copy + immediate full clipboard restoration for custom-rendered views like WeChat.
@MainActor
public enum SelectionReader {
    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private static var isReadingViaClipboard = false

    public static func readSelectedText() async -> String? {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let myBundleID = Bundle.main.bundleIdentifier

        // 1. Direct Accessibility selection read off the Main Thread with strict 150ms timeout
        if let frontApp, frontApp.bundleIdentifier != myBundleID {
            let axText = await Task.detached(priority: .userInitiated) {
                readSelectedTextViaAX(app: frontApp)
            }.value
            if let axText, !axText.isEmpty {
                return axText
            }
        }

        // 2. Fallback: lossless Cmd+C copy + restore original clipboard
        return await readSelectedTextViaClipboardFallback()
    }

    nonisolated private static func readSelectedTextViaAX(app: NSRunningApplication) -> String? {
        guard AccessibilityPermission.isTrusted else { return nil }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXSafeHelper.configureTimeouts(for: axApp, seconds: 0.15)
        AXSafeHelper.enableManualAccessibilityOnceIfNeeded(
            pid: app.processIdentifier,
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
                targetElement = unsafeBitCast(obj, to: AXUIElement.self)
            }
        }

        guard let element = targetElement else { return nil }
        AXSafeHelper.configureTimeouts(for: element, seconds: 0.15)

        // Never read selected text from secure password fields
        var roleVal: CFTypeRef?
        var subroleVal: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleVal)
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleVal)
        if (roleVal as? String) == "AXSecureTextField" || (subroleVal as? String) == "AXSecureTextField" {
            return nil
        }

        var selectedVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedVal) == .success,
           let raw = selectedVal as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func readSelectedTextViaClipboardFallback() async -> String? {
        guard AccessibilityPermission.isTrusted else { return nil }
        guard !isReadingViaClipboard else { return nil }
        isReadingViaClipboard = true
        defer { isReadingViaClipboard = false }

        let pasteboard = NSPasteboard.general
        let snapshot = capturePasteboard(pasteboard)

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
        // Restore user's original clipboard cleanly if nothing else modified it
        if pasteboard.changeCount == afterCopyCount {
            restorePasteboard(snapshot, to: pasteboard)
        }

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

    private static func capturePasteboard(_ pasteboard: NSPasteboard) -> PasteboardSnapshot {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
            return PasteboardSnapshot(items: [])
        }
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        for item in items {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            if !dict.isEmpty {
                saved.append(dict)
            }
        }
        return PasteboardSnapshot(items: saved)
    }

    private static func restorePasteboard(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }
        var restored: [NSPasteboardItem] = []
        for dict in snapshot.items {
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            restored.append(item)
        }
        pasteboard.writeObjects(restored)
    }
}
