import Carbon
import Cocoa
import TransCore

/// Restores focus to the original chat app, pastes translated text cleanly,
/// optionally presses the chat send key, and restores the user's previous clipboard contents.
public enum TextInjector {
    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    /// Inject `text` into `targetApp`'s active input box.
    /// `onInjectionFinished` fires on the main queue right after paste (and optional auto-send) completes.
    public static func inject(
        text: String,
        into targetApp: NSRunningApplication?,
        autoSend: Bool,
        autoSendKey: AutoSendKey,
        onInjectionFinished: (() -> Void)? = nil
    ) {
        let pasteboard = NSPasteboard.general
        let snapshot = capturePasteboard(pasteboard)

        // 1. Place translated text onto clipboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let injectedChangeCount = pasteboard.changeCount

        // 2. Return focus to original chat application
        if let targetApp, !targetApp.isTerminated {
            if #available(macOS 14.0, *) {
                targetApp.activate()
            } else {
                targetApp.activate(options: [.activateIgnoringOtherApps])
            }
        }

        // 3. After focus returns, paste with Cmd+V (slightly higher delay ensures Qt/Electron apps like WeChat are ready)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.095) {
            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

            // 4. Optional auto-send
            if autoSend {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.095) {
                    let sendFlags: CGEventFlags = (autoSendKey == .cmdEnter) ? .maskCommand : []
                    postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: sendFlags)

                    if let onInjectionFinished {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                            onInjectionFinished()
                        }
                    }
                }
            } else if let onInjectionFinished {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
                    onInjectionFinished()
                }
            }

            // 5. Restore original clipboard if nothing else wrote to it meanwhile
            let restoreDelay = autoSend ? 0.42 : 0.36
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                guard pasteboard.changeCount == injectedChangeCount else { return }
                restorePasteboard(snapshot, to: pasteboard)
            }
        }
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        // Use .privateState so synthetic modifier flags (e.g. ⌘) can NEVER leak or stick in global HID state!
        guard let source = CGEventSource(stateID: .privateState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.setIntegerValueField(.eventSourceUserData, value: TypingInterceptTap.syntheticEventTag)
        keyUp.setIntegerValueField(.eventSourceUserData, value: TypingInterceptTap.syntheticEventTag)
        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }

    private static func capturePasteboard(_ pasteboard: NSPasteboard) -> PasteboardSnapshot {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
            return PasteboardSnapshot(items: [])
        }
        var savedItems: [[NSPasteboard.PasteboardType: Data]] = []
        for item in items {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            if !dict.isEmpty {
                savedItems.append(dict)
            }
        }
        return PasteboardSnapshot(items: savedItems)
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
