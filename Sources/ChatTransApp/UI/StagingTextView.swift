import Carbon
import Cocoa
import TransCore

/// Custom NSTextView for the staging box:
/// - 100% preserves native macOS Chinese IME composition (`hasMarkedText()` check)
/// - Handles customizable 2-step Confirm Key (Enter / Tab / Space / Cmd+Enter)
/// - Supports Shift+Enter newline, Esc dismiss, and Cmd+Enter quick-send
public final class StagingTextView: NSTextView {
    public var confirmKey: ConfirmKey = .enter {
        didSet { needsDisplay = true }
    }

    public var targetLanguageName: String = "英语" {
        didSet { needsDisplay = true }
    }

    public var placeholderText: String {
        "输入内容，按 \(confirmKey.shortLabel) 翻译为\(targetLanguageName)..."
    }

    public var onConfirm: ((_ forceAutoSend: Bool) -> Void)?
    public var onEscape: (() -> Void)?
    public var onTextEdited: ((_ text: String, _ hasMarkedText: Bool) -> Void)?

    public static func make(frame frameRect: NSRect) -> StagingTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: frameRect.width, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        return StagingTextView(frame: frameRect, textContainer: container)
    }

    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        drawsBackground = false
        font = NSFont.systemFont(ofSize: 15, weight: .regular)
        textColor = .labelColor
        insertionPointColor = .controlAccentColor
        textContainerInset = NSSize(width: 2, height: 6)
        minSize = NSSize(width: 0, height: 0)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
    }

    public override func keyDown(with event: NSEvent) {
        // CRITICAL: Never intercept keys while the user's Chinese IME is actively composing Pinyin/candidates!
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let keyCode = Int(event.keyCode)

        // Escape always dismisses the staging panel
        if keyCode == kVK_Escape && mods.isEmpty {
            onEscape?()
            return
        }

        // Return / Numpad Enter
        if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter {
            switch confirmKey {
            case .enter:
                if mods.isEmpty {
                    onConfirm?(false)
                    return
                } else if mods == [.shift] {
                    insertNewlineIgnoringFieldEditor(nil)
                    return
                } else if mods == [.command] {
                    onConfirm?(true)
                    return
                }
            case .cmdEnter:
                if mods == [.command] {
                    onConfirm?(false)
                    return
                } else if mods.isEmpty || mods == [.shift] {
                    insertNewlineIgnoringFieldEditor(nil)
                    return
                }
            case .tab, .space:
                if mods == [.command] {
                    onConfirm?(true)
                    return
                } else if mods.isEmpty || mods == [.shift] {
                    insertNewlineIgnoringFieldEditor(nil)
                    return
                }
            }
        }

        // Tab
        if keyCode == kVK_Tab && confirmKey == .tab && mods.isEmpty {
            onConfirm?(false)
            return
        }

        // Space
        if keyCode == kVK_Space && confirmKey == .space {
            if mods.isEmpty {
                onConfirm?(false)
                return
            } else if mods == [.shift] {
                insertText(" ", replacementRange: selectedRange())
                return
            }
        }

        super.keyDown(with: event)
    }

    public override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextEdited?(string, hasMarkedText())
    }

    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
        onTextEdited?(self.string, hasMarkedText())
    }

    public override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
        onTextEdited?(self.string, hasMarkedText())
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .regular),
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let inset = textContainerInset
            let pad = textContainer?.lineFragmentPadding ?? 5
            let point = NSPoint(x: inset.width + pad, y: inset.height)
            (placeholderText as NSString).draw(at: point, withAttributes: attrs)
        }
    }
}
