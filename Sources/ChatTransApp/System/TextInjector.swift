import Carbon
import Cocoa
import TransCore

/// Coordinates temporary clipboard swaps across `TextInjector` and `SelectionReader` so overlapping
/// operations always preserve and restore the user's true original clipboard contents.
@MainActor
public final class ClipboardTransactionManager {
    public static let shared = ClipboardTransactionManager()

    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private var savedOriginalSnapshot: PasteboardSnapshot?
    private var pendingRestoreWorkItem: DispatchWorkItem?
    private var activeTransactionID: UInt64 = 0

    private init() {}

    /// Captures the user's real clipboard snapshot if no temporary transaction is already active,
    /// and cancels any earlier pending restore timer. Returns a transaction token.
    public func beginTemporaryTransaction() -> UInt64 {
        pendingRestoreWorkItem?.cancel()
        pendingRestoreWorkItem = nil
        activeTransactionID &+= 1
        if savedOriginalSnapshot == nil {
            savedOriginalSnapshot = capturePasteboard(NSPasteboard.general)
        }
        return activeTransactionID
    }

    /// Restores the original clipboard immediately if no newer transaction has started and nothing external
    /// modified the pasteboard since `expectedChangeCount`.
    public func finishImmediately(transactionID: UInt64, expectedChangeCount: Int) {
        guard transactionID == activeTransactionID else { return }
        pendingRestoreWorkItem?.cancel()
        pendingRestoreWorkItem = nil
        let pasteboard = NSPasteboard.general
        if let snapshot = savedOriginalSnapshot, pasteboard.changeCount == expectedChangeCount {
            restorePasteboard(snapshot, to: pasteboard)
        }
        savedOriginalSnapshot = nil
    }

    /// Schedules restoration of the original clipboard after `delay` seconds (allowing target apps time to read Cmd+V).
    public func scheduleRestore(transactionID: UInt64, expectedChangeCount: Int, after delay: TimeInterval) {
        guard transactionID == activeTransactionID else { return }
        pendingRestoreWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, transactionID == self.activeTransactionID else { return }
                self.pendingRestoreWorkItem = nil
                let pasteboard = NSPasteboard.general
                if let snapshot = self.savedOriginalSnapshot, pasteboard.changeCount == expectedChangeCount {
                    self.restorePasteboard(snapshot, to: pasteboard)
                }
                self.savedOriginalSnapshot = nil
            }
        }
        pendingRestoreWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func capturePasteboard(_ pasteboard: NSPasteboard) -> PasteboardSnapshot {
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

    private func restorePasteboard(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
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

/// Restores focus to the original chat app, pastes translated text cleanly,
/// optionally presses the chat send key, and restores the user's previous clipboard contents.
@MainActor
public enum TextInjector {
    /// Cooperatively yields activation on macOS 14+ before activating `targetApp` so focus transfer is reliable.
    public static func activateApp(_ targetApp: NSRunningApplication?) {
        guard let targetApp, !targetApp.isTerminated else { return }
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: targetApp)
            targetApp.activate()
        } else {
            targetApp.activate(options: [.activateIgnoringOtherApps])
        }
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
        let txID = ClipboardTransactionManager.shared.beginTemporaryTransaction()

        // 1. Place translated text onto clipboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let injectedChangeCount = pasteboard.changeCount

        // 2. Cooperatively return focus to original chat application
        activateApp(targetApp)

        // 3. After focus returns, verify target is frontmost (or wait briefly) before pasting Cmd+V
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 95_000_000)

            // Wait up to an extra 80ms if macOS is still finishing app activation
            if let targetApp, !targetApp.isTerminated {
                for _ in 0..<4 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp.processIdentifier {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }

            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

            // 4. Optional auto-send
            if autoSend {
                try? await Task.sleep(nanoseconds: 95_000_000)
                let sendFlags: CGEventFlags = (autoSendKey == .cmdEnter) ? .maskCommand : []
                postKeyCombo(keyCode: CGKeyCode(kVK_Return), flags: sendFlags)
                try? await Task.sleep(nanoseconds: 90_000_000)
                onInjectionFinished?()
            } else {
                try? await Task.sleep(nanoseconds: 70_000_000)
                onInjectionFinished?()
            }

            // 5. Restore original clipboard if no newer transaction or external copy happened
            let restoreDelay = autoSend ? 0.33 : 0.30
            ClipboardTransactionManager.shared.scheduleRestore(
                transactionID: txID,
                expectedChangeCount: injectedChangeCount,
                after: restoreDelay
            )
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
}
