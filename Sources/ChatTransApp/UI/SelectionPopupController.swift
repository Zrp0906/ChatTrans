import Carbon
import Cocoa
import TransCore

/// Editable source text view inside the selection translation popup.
/// Preserves native macOS IME composition (`hasMarkedText()`) and triggers re-translation on Enter / ⌘Enter (or Tab when configured).
final class PopupSourceTextView: NSTextView {
    var confirmKey: ConfirmKey = .enter
    var onTranslateRequested: (() -> Void)?
    var onEscapePressed: (() -> Void)?
    var onTextChanged: ((String) -> Void)?

    static func make(frame frameRect: NSRect) -> PopupSourceTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: frameRect.width, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        return PopupSourceTextView(frame: frameRect, textContainer: container)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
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
        isEditable = true
        isSelectable = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        drawsBackground = false
        font = NSFont.systemFont(ofSize: 14, weight: .regular)
        textColor = .labelColor
        insertionPointColor = .controlAccentColor
        textContainerInset = NSSize(width: 4, height: 6)
        minSize = NSSize(width: 0, height: 0)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
        textContainer?.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
    }

    override func keyDown(with event: NSEvent) {
        // Never intercept while user's IME is composing Pinyin/Kana/Hangul
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let keyCode = Int(event.keyCode)

        if keyCode == kVK_Escape && mods.isEmpty {
            onEscapePressed?()
            return
        }

        // Enter or Cmd+Enter triggers re-translation; Shift+Enter inserts a newline
        if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter {
            if mods == [.shift] {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if mods.isEmpty || mods == [.command] {
                onTranslateRequested?()
                return
            }
        }

        // Also honor Tab if user chose Tab as their confirm key
        if keyCode == kVK_Tab && confirmKey == .tab && mods.isEmpty {
            onTranslateRequested?()
            return
        }

        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        onTextChanged?(string)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onTextChanged?(self.string)
    }

    override func unmarkText() {
        super.unmarkText()
        onTextChanged?(self.string)
    }
}

/// Borderless floating panel for displaying and interactively editing highlight/selection translations.
final class SelectionPopupPanel: NSPanel {
    var onEscapePressed: (() -> Void)?
    var onCopyShortcut: (() -> Bool)?
    var onRetranslateShortcut: (() -> Void)?
    var onCycleEngineShortcut: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private var isComposingIME: Bool {
        (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    override func cancelOperation(_ sender: Any?) {
        guard !isComposingIME else { return }
        onEscapePressed?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let keyCode = Int(event.keyCode)

        if keyCode == kVK_Escape && mods.isEmpty {
            if isComposingIME {
                return false
            }
            onEscapePressed?()
            return true
        }
        if mods == [.command], (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter) {
            onRetranslateShortcut?()
            return true
        }
        if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "r" {
            onRetranslateShortcut?()
            return true
        }
        if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "e" {
            onCycleEngineShortcut?()
            return true
        }
        if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "c" {
            if onCopyShortcut?() == true {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Interactive floating translation card:
/// - Selectable source & target languages + one-click swap (auto re-translates immediately)
/// - Editable source input supporting Enter / ⌘Enter / ⌘R to re-translate (and ⇧Enter newline)
/// - Scrollable selectable translated output with one-click copy & pin
@MainActor
public final class SelectionPopupController: NSObject, NSWindowDelegate {
    private let panel: SelectionPopupPanel
    private let visualEffect = NSVisualEffectView()

    // Header (language controls + window controls)
    private let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let swapButton = NSButton(title: "", target: nil, action: nil)
    private let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let pinButton = NSButton(title: "", target: nil, action: nil)
    private let closeButton = NSButton(title: "", target: nil, action: nil)

    // Editable source box
    private let sourceBox = NSView()
    private let sourceScrollView = NSScrollView()
    private let sourceTextView = PopupSourceTextView.make(frame: NSRect(x: 0, y: 0, width: 400, height: 48))

    // Middle status + action bar
    private let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let translateButton = NSButton(title: "翻译", target: nil, action: nil)
    private let copyButton = NSButton(title: "复制", target: nil, action: nil)
    private let divider = NSBox()

    // Translated text output
    private let accentBar = NSView()
    private let resultScrollView = NSScrollView()
    private let resultTextView = NSTextView()
    private let fixKeyButton = NSButton(title: "去配置密钥", target: nil, action: nil)

    // Footer
    private let footerDivider = NSBox()
    private let hintLabel = NSTextField(labelWithString: "Enter 重译 · ⌘E 切引擎 · ⌘C 复制译文 · Esc 关闭")

    private var sourceHeightConstraint: NSLayoutConstraint!
    private var resultHeightConstraint: NSLayoutConstraint!
    private var resultScrollTrailingConstraint: NSLayoutConstraint!

    private let panelWidth: CGFloat = 456
    private let sourceLanguages: [DeepLLanguage] = DeepLLanguage.allCases
    private let targetLanguages: [DeepLLanguage] = DeepLLanguage.targetLanguages
    private let engines: [TranslationEngine] = TranslationEngine.allCases

    private var selectedSource: DeepLLanguage = .auto
    private var selectedTarget: DeepLLanguage = .zhHans
    private var activeEngine: TranslationEngine = ConfigStore.shared.config.activeEngine
    private var lastDetectedLanguage: DeepLLanguage?

    private var isPinned = false
    private var isOpeningPopupMenu = false
    private var popupCloseTask: Task<Void, Never>?
    private var currentTranslatedText = ""
    private var translationTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0
    private var previousApp: NSRunningApplication?
    private var configObserverID: UUID?

    public var onOpenSettings: (() -> Void)?
    public var onVisibilityChanged: ((_ isVisible: Bool) -> Void)?
    public var onKeyStatusChanged: ((_ isKey: Bool) -> Void)?

    public override init() {
        self.panel = SelectionPopupPanel(
            contentRect: NSRect(x: 0, y: 0, width: 446, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        setupPanel()
        setupViews()
        bindHandlers()
        sourceTextView.confirmKey = ConfigStore.shared.config.confirmKey

        configObserverID = ConfigStore.shared.addObserver { [weak self] cfg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sourceTextView.confirmKey = cfg.confirmKey
                if !self.panel.isVisible {
                    self.activeEngine = cfg.activeEngine
                    self.syncEnginePopup()
                }
            }
        }
    }

    deinit {
        if let id = configObserverID {
            ConfigStore.shared.removeObserver(id)
        }
        NotificationCenter.default.removeObserver(self)
    }

    public var isVisible: Bool {
        panel.isVisible
    }

    public var isKeyWindow: Bool {
        panel.isKeyWindow
    }

    /// Dismisses the popup only when it is not pinned by the user (preserving pinned reference translations).
    public func dismissIfNotPinned(restorePreviousApp: Bool = false) {
        guard panel.isVisible, !isPinned else { return }
        dismiss(restorePreviousApp: restorePreviousApp)
    }

    /// Show the interactive popup near `screenPoint` with `text` prefilled and auto-inferred languages.
    public func showAndTranslate(text: String, near screenPoint: NSPoint, sourceApp: NSRunningApplication?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let sourceApp, sourceApp.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = sourceApp
        }

        // Auto-infer smart initial direction (Foreign -> Simplified Chinese; Chinese -> English)
        let inferred = DeepLClient.inferDirection(for: trimmed)
        selectedSource = inferred.sourceLanguage
        selectedTarget = inferred.targetLanguage
        activeEngine = ConfigStore.shared.config.activeEngine
        syncEnginePopup()
        lastDetectedLanguage = nil
        syncLanguagePopups()

        sourceTextView.string = trimmed
        sourceTextView.confirmKey = ConfigStore.shared.config.confirmKey
        sourceTextView.setSelectedRange(NSRange(location: (trimmed as NSString).length, length: 0))

        let initialSize = NSSize(width: panelWidth, height: computeDesiredHeight())
        let frame = popupFrame(for: initialSize, near: screenPoint)
        visualEffect.state = .active
        panel.setFrame(frame, display: true)

        onVisibilityChanged?(true)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(sourceTextView)

        performTranslation(bypassCache: false)
    }

    public func dismiss(restorePreviousApp: Bool = false) {
        translationTask?.cancel()
        translationTask = nil
        requestGeneration &+= 1
        isPinned = false
        updatePinAppearance()
        let wasVisible = panel.isVisible
        visualEffect.state = .inactive
        panel.orderOut(nil)
        if wasVisible {
            onVisibilityChanged?(false)
        }

        if restorePreviousApp, let app = previousApp, !app.isTerminated {
            TextInjector.activateApp(app)
        }
    }

    // MARK: - Translation Execution

    private func performTranslation(bypassCache: Bool) {
        let text = sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            translationTask?.cancel()
            spinner.stopAnimation(nil)
            currentTranslatedText = ""
            resultTextView.textColor = .tertiaryLabelColor
            resultTextView.string = "请输入要翻译的内容，按 Enter 翻译"
            metaLabel.stringValue = ""
            resizeKeepingTopAnchored()
            return
        }

        translationTask?.cancel()
        requestGeneration &+= 1
        let gen = requestGeneration
        currentTranslatedText = ""
        copyButton.title = "复制"
        fixKeyButton.isHidden = true
        resultScrollTrailingConstraint.constant = -12
        metaLabel.stringValue = ""
        syncEnginePopup()
        statusLabel.stringValue = "翻译中..."
        resultTextView.textColor = .secondaryLabelColor
        resultTextView.string = "正在翻译..."
        spinner.startAnimation(nil)
        resizeKeepingTopAnchored()

        let src = selectedSource
        let tgt = selectedTarget
        let engine = activeEngine

        translationTask = Task { @MainActor [weak self] in
            do {
                let output = try await TranslationService.shared.translate(
                    text,
                    source: src,
                    target: tgt,
                    overrideEngine: engine,
                    bypassCache: bypassCache
                )
                guard !Task.isCancelled, let self, self.requestGeneration == gen else { return }
                self.spinner.stopAnimation(nil)
                self.currentTranslatedText = output.translatedText
                self.lastDetectedLanguage = output.detectedLanguage

                if src == .auto, let detected = output.detectedLanguage {
                    self.statusLabel.stringValue = "识别为\(detected.displayName)"
                } else {
                    self.statusLabel.stringValue = ""
                }

                self.metaLabel.stringValue = output.fromCache ? "⚡ 缓存" : "\(output.latencyMs)ms"
                self.renderResult(output)
                self.fixKeyButton.isHidden = true
                self.resultScrollTrailingConstraint.constant = -12
                self.resizeKeepingTopAnchored()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.requestGeneration == gen else { return }
                self.spinner.stopAnimation(nil)
                self.currentTranslatedText = ""
                self.statusLabel.stringValue = ""
                self.resultTextView.textColor = .systemOrange
                self.resultTextView.string = error.localizedDescription
                let msg = error.localizedDescription
                let showFix = !ConfigStore.shared.config.isEngineConfigured(engine)
                    || msg.contains("403") || msg.contains("[108]") || msg.contains("[110]") || msg.contains("[202]") || msg.contains("密钥") || msg.contains("API Key")
                self.fixKeyButton.isHidden = !showFix
                self.resultScrollTrailingConstraint.constant = showFix ? -108 : -12
                self.resizeKeepingTopAnchored()
            }
        }
    }

    private func renderResult(_ output: TranslationOutput) {
        let attributed = NSMutableAttributedString(
            string: output.translatedText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
        )
        if let dict = output.dictionaryDetails, !dict.isEmpty {
            attributed.append(NSAttributedString(
                string: "\n\n" + dict,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            ))
        }
        resultTextView.textStorage?.setAttributedString(attributed)
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        onKeyStatusChanged?(true)
    }

    public func windowDidResignKey(_ notification: Notification) {
        if isPinned {
            onKeyStatusChanged?(false)
            return
        }
        guard panel.isVisible, !isOpeningPopupMenu else { return }
        dismiss(restorePreviousApp: false)
    }

    // MARK: - UI Setup

    private func setupPanel() {
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .utilityWindow

        panel.onEscapePressed = { [weak self] in
            self?.dismiss(restorePreviousApp: true)
        }
        panel.onRetranslateShortcut = { [weak self] in
            self?.performTranslation(bypassCache: true)
        }
        panel.onCycleEngineShortcut = { [weak self] in
            self?.cycleEngine()
        }
        panel.onCopyShortcut = { [weak self] in
            guard let self else { return false }
            // Preserve normal Cmd+C if user explicitly highlighted text in the focused box
            if self.panel.firstResponder === self.sourceTextView,
               self.sourceTextView.selectedRange().length > 0 {
                return false
            }
            if self.panel.firstResponder === self.resultTextView,
               self.resultTextView.selectedRange().length > 0 {
                return false
            }
            guard !self.currentTranslatedText.isEmpty else { return false }
            self.copyTranslation()
            return true
        }
    }

    private func setupViews() {
        visualEffect.material = .popover
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .inactive
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 14
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 1
        visualEffect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        panel.contentView = visualEffect

        // Header bar: [Source ▾] ⇄ [Target ▾]     📌 ✕
        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false

        configureLanguagePopup(sourcePopup, languages: sourceLanguages, action: #selector(sourceLanguageChanged))
        configureLanguagePopup(targetPopup, languages: targetLanguages, action: #selector(targetLanguageChanged))

        swapButton.bezelStyle = .inline
        swapButton.isBordered = false
        if let img = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "互换语言") {
            swapButton.image = img
            swapButton.imagePosition = .imageOnly
        } else {
            swapButton.title = "⇄"
        }
        swapButton.contentTintColor = .secondaryLabelColor
        swapButton.target = self
        swapButton.action = #selector(swapLanguagesClicked)
        swapButton.toolTip = "互换源语言与目标语言"
        swapButton.translatesAutoresizingMaskIntoConstraints = false

        pinButton.bezelStyle = .inline
        pinButton.isBordered = false
        pinButton.target = self
        pinButton.action = #selector(togglePin)
        pinButton.toolTip = "钉住浮窗（点外部不自动关闭）"
        pinButton.translatesAutoresizingMaskIntoConstraints = false
        updatePinAppearance()

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        if let xmark = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭") {
            closeButton.image = xmark
            closeButton.imagePosition = .imageOnly
        } else {
            closeButton.title = "×"
        }
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        headerView.addSubview(sourcePopup)
        headerView.addSubview(swapButton)
        headerView.addSubview(targetPopup)
        headerView.addSubview(pinButton)
        headerView.addSubview(closeButton)

        // Editable source container
        sourceBox.wantsLayer = true
        sourceBox.layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.32).cgColor
        sourceBox.layer?.cornerRadius = 8
        sourceBox.layer?.borderWidth = 0.8
        sourceBox.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        sourceBox.translatesAutoresizingMaskIntoConstraints = false

        sourceScrollView.translatesAutoresizingMaskIntoConstraints = false
        sourceScrollView.drawsBackground = false
        sourceScrollView.borderType = .noBorder
        sourceScrollView.hasVerticalScroller = true
        sourceScrollView.autohidesScrollers = true
        sourceScrollView.documentView = sourceTextView
        sourceBox.addSubview(sourceScrollView)

        // Middle action bar
        let actionBar = NSView()
        actionBar.translatesAutoresizingMaskIntoConstraints = false

        configureEnginePopup(enginePopup, action: #selector(engineChanged))

        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        metaLabel.textColor = .tertiaryLabelColor
        metaLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        translateButton.bezelStyle = .recessed
        translateButton.isBordered = true
        translateButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        translateButton.target = self
        translateButton.action = #selector(translateClicked)
        translateButton.toolTip = "重新翻译（Enter / ⌘Enter）"
        translateButton.translatesAutoresizingMaskIntoConstraints = false

        copyButton.bezelStyle = .recessed
        copyButton.isBordered = true
        copyButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        copyButton.target = self
        copyButton.action = #selector(copyClicked)
        copyButton.toolTip = "复制译文（⌘C）"
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        actionBar.addSubview(enginePopup)
        actionBar.addSubview(statusLabel)
        actionBar.addSubview(metaLabel)
        actionBar.addSubview(spinner)
        actionBar.addSubview(translateButton)
        actionBar.addSubview(copyButton)

        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        // Translated text output
        accentBar.wantsLayer = true
        accentBar.layer?.cornerRadius = 1.5
        accentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        accentBar.translatesAutoresizingMaskIntoConstraints = false

        resultTextView.isEditable = false
        resultTextView.isSelectable = true
        resultTextView.drawsBackground = false
        resultTextView.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        resultTextView.textColor = .labelColor
        resultTextView.textContainerInset = NSSize(width: 2, height: 6)
        resultTextView.isVerticallyResizable = true
        resultTextView.isHorizontallyResizable = false
        resultTextView.autoresizingMask = [.width]
        resultTextView.textContainer?.widthTracksTextView = true

        resultScrollView.translatesAutoresizingMaskIntoConstraints = false
        resultScrollView.drawsBackground = false
        resultScrollView.borderType = .noBorder
        resultScrollView.hasVerticalScroller = true
        resultScrollView.autohidesScrollers = true
        resultScrollView.documentView = resultTextView

        fixKeyButton.bezelStyle = .rounded
        fixKeyButton.controlSize = .small
        fixKeyButton.target = self
        fixKeyButton.action = #selector(openSettingsClicked)
        fixKeyButton.isHidden = true
        fixKeyButton.translatesAutoresizingMaskIntoConstraints = false

        // Footer
        footerDivider.boxType = .separator
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        visualEffect.addSubview(headerView)
        visualEffect.addSubview(sourceBox)
        visualEffect.addSubview(actionBar)
        visualEffect.addSubview(divider)
        visualEffect.addSubview(accentBar)
        visualEffect.addSubview(resultScrollView)
        visualEffect.addSubview(fixKeyButton)
        visualEffect.addSubview(footerDivider)
        visualEffect.addSubview(hintLabel)

        sourceHeightConstraint = sourceBox.heightAnchor.constraint(equalToConstant: 52)
        resultHeightConstraint = resultScrollView.heightAnchor.constraint(equalToConstant: 52)
        resultScrollTrailingConstraint = resultScrollView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12)

        NSLayoutConstraint.activate([
            // Header
            headerView.topAnchor.constraint(equalTo: visualEffect.topAnchor, constant: 9),
            headerView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            headerView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),
            headerView.heightAnchor.constraint(equalToConstant: 24),

            sourcePopup.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            sourcePopup.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            sourcePopup.heightAnchor.constraint(equalToConstant: 22),

            swapButton.leadingAnchor.constraint(equalTo: sourcePopup.trailingAnchor, constant: 4),
            swapButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            swapButton.widthAnchor.constraint(equalToConstant: 22),
            swapButton.heightAnchor.constraint(equalToConstant: 20),

            targetPopup.leadingAnchor.constraint(equalTo: swapButton.trailingAnchor, constant: 4),
            targetPopup.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            targetPopup.heightAnchor.constraint(equalToConstant: 22),

            closeButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),

            pinButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            pinButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            pinButton.widthAnchor.constraint(equalToConstant: 18),
            pinButton.heightAnchor.constraint(equalToConstant: 18),

            // Editable source box
            sourceBox.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 8),
            sourceBox.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            sourceBox.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),
            sourceHeightConstraint,

            sourceScrollView.topAnchor.constraint(equalTo: sourceBox.topAnchor, constant: 2),
            sourceScrollView.bottomAnchor.constraint(equalTo: sourceBox.bottomAnchor, constant: -2),
            sourceScrollView.leadingAnchor.constraint(equalTo: sourceBox.leadingAnchor, constant: 4),
            sourceScrollView.trailingAnchor.constraint(equalTo: sourceBox.trailingAnchor, constant: -4),

            // Middle action bar
            actionBar.topAnchor.constraint(equalTo: sourceBox.bottomAnchor, constant: 6),
            actionBar.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 14),
            actionBar.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),
            actionBar.heightAnchor.constraint(equalToConstant: 22),

            enginePopup.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor),
            enginePopup.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            enginePopup.heightAnchor.constraint(equalToConstant: 21),

            statusLabel.leadingAnchor.constraint(equalTo: enginePopup.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),

            metaLabel.leadingAnchor.constraint(equalTo: statusLabel.trailingAnchor, constant: 6),
            metaLabel.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: translateButton.leadingAnchor, constant: -6),

            spinner.leadingAnchor.constraint(equalTo: statusLabel.trailingAnchor, constant: 6),
            spinner.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),

            copyButton.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor),
            copyButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            copyButton.heightAnchor.constraint(equalToConstant: 20),

            translateButton.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -6),
            translateButton.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            translateButton.heightAnchor.constraint(equalToConstant: 20),

            divider.topAnchor.constraint(equalTo: actionBar.bottomAnchor, constant: 5),
            divider.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),

            // Result area
            resultScrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 5),
            resultScrollView.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 8),
            resultScrollTrailingConstraint,
            resultHeightConstraint,

            accentBar.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 14),
            accentBar.topAnchor.constraint(equalTo: resultScrollView.topAnchor, constant: 6),
            accentBar.bottomAnchor.constraint(equalTo: resultScrollView.bottomAnchor, constant: -6),
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            fixKeyButton.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -14),
            fixKeyButton.centerYAnchor.constraint(equalTo: resultScrollView.centerYAnchor),

            // Footer
            footerDivider.topAnchor.constraint(equalTo: resultScrollView.bottomAnchor, constant: 5),
            footerDivider.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            footerDivider.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),

            hintLabel.topAnchor.constraint(equalTo: footerDivider.bottomAnchor, constant: 5),
            hintLabel.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 14),
            hintLabel.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -14),
            hintLabel.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor, constant: -7)
        ])
    }

    private func configureLanguagePopup(_ popup: NSPopUpButton, languages: [DeepLLanguage], action: Selector) {
        popup.controlSize = .small
        popup.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        popup.bezelStyle = .recessed
        popup.isBordered = true
        popup.removeAllItems()
        for lang in languages {
            popup.addItem(withTitle: lang.displayName)
        }
        popup.target = self
        popup.action = action
        popup.translatesAutoresizingMaskIntoConstraints = false

        // Guard against resignKey firing while the dropdown menu is open
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(popupMenuWillOpen),
            name: NSPopUpButton.willPopUpNotification,
            object: popup
        )
        if let menu = popup.menu {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(popupMenuDidClose),
                name: NSMenu.didEndTrackingNotification,
                object: menu
            )
        }
    }

    private func configureEnginePopup(_ popup: NSPopUpButton, action: Selector) {
        popup.controlSize = .small
        popup.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        popup.bezelStyle = .recessed
        popup.isBordered = true
        popup.removeAllItems()
        for engine in engines {
            popup.addItem(withTitle: engine.shortName)
        }
        popup.target = self
        popup.action = action
        popup.toolTip = "切换翻译引擎（DeepL / 有道，快捷键 ⌘E）"
        popup.translatesAutoresizingMaskIntoConstraints = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(popupMenuWillOpen),
            name: NSPopUpButton.willPopUpNotification,
            object: popup
        )
        if let menu = popup.menu {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(popupMenuDidClose),
                name: NSMenu.didEndTrackingNotification,
                object: menu
            )
        }
    }

    private func syncEnginePopup() {
        if let idx = engines.firstIndex(of: activeEngine) {
            enginePopup.selectItem(at: idx)
        }
    }

    private func bindHandlers() {
        sourceTextView.onTranslateRequested = { [weak self] in
            self?.performTranslation(bypassCache: false)
        }
        sourceTextView.onEscapePressed = { [weak self] in
            self?.dismiss(restorePreviousApp: true)
        }
        sourceTextView.onTextChanged = { [weak self] _ in
            self?.resizeKeepingTopAnchored()
        }
    }

    private func syncLanguagePopups() {
        if let sIdx = sourceLanguages.firstIndex(of: selectedSource) {
            sourcePopup.selectItem(at: sIdx)
        }
        if let tIdx = targetLanguages.firstIndex(of: selectedTarget) {
            targetPopup.selectItem(at: tIdx)
        }
    }

    // MARK: - Actions

    @objc private func popupMenuWillOpen() {
        popupCloseTask?.cancel()
        popupCloseTask = nil
        isOpeningPopupMenu = true
    }

    @objc private func popupMenuDidClose() {
        popupCloseTask?.cancel()
        popupCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            self?.isOpeningPopupMenu = false
        }
    }

    @objc private func sourceLanguageChanged() {
        let idx = sourcePopup.indexOfSelectedItem
        guard idx >= 0 && idx < sourceLanguages.count else { return }
        selectedSource = sourceLanguages[idx]
        performTranslation(bypassCache: false)
        panel.makeFirstResponder(sourceTextView)
    }

    @objc private func targetLanguageChanged() {
        let idx = targetPopup.indexOfSelectedItem
        guard idx >= 0 && idx < targetLanguages.count else { return }
        selectedTarget = targetLanguages[idx]
        performTranslation(bypassCache: false)
        panel.makeFirstResponder(sourceTextView)
    }

    @objc private func swapLanguagesClicked() {
        let currentEffectiveSource = (selectedSource == .auto)
            ? (lastDetectedLanguage ?? (selectedTarget == .zhHans ? .en : .zhHans))
            : selectedSource

        let nextSource = selectedTarget
        var nextTarget = (currentEffectiveSource == .auto) ? .zhHans : currentEffectiveSource
        if nextTarget == nextSource {
            nextTarget = (nextSource == .zhHans) ? .en : .zhHans
        }

        selectedSource = nextSource
        selectedTarget = nextTarget
        lastDetectedLanguage = nil
        syncLanguagePopups()

        // If we already have translated text, swap it into the source box so the user can reverse-check or continue!
        if !currentTranslatedText.isEmpty {
            sourceTextView.string = currentTranslatedText
            sourceTextView.setSelectedRange(NSRange(location: (currentTranslatedText as NSString).length, length: 0))
        }
        performTranslation(bypassCache: false)
        panel.makeFirstResponder(sourceTextView)
    }

    @objc private func engineChanged() {
        let idx = enginePopup.indexOfSelectedItem
        guard idx >= 0 && idx < engines.count else { return }
        let chosen = engines[idx]
        activeEngine = chosen
        ConfigStore.shared.update { $0.activeEngine = chosen }
        performTranslation(bypassCache: false)
        panel.makeFirstResponder(sourceTextView)
    }

    private func cycleEngine() {
        let next = activeEngine.next
        activeEngine = next
        ConfigStore.shared.update { $0.activeEngine = next }
        syncEnginePopup()
        performTranslation(bypassCache: false)
        panel.makeFirstResponder(sourceTextView)
    }

    @objc private func translateClicked() {
        performTranslation(bypassCache: false)
        panel.makeFirstResponder(sourceTextView)
    }

    @objc private func copyClicked() {
        copyTranslation()
    }

    private func copyTranslation() {
        guard !currentTranslatedText.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(currentTranslatedText, forType: .string)
        copyButton.title = "已复制 ✓"
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.copyButton.title = "复制"
        }
    }

    @objc private func togglePin() {
        isPinned.toggle()
        updatePinAppearance()
    }

    private func updatePinAppearance() {
        let symbol = isPinned ? "pin.fill" : "pin"
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "钉住") {
            pinButton.image = img
            pinButton.imagePosition = .imageOnly
        } else {
            pinButton.title = isPinned ? "📌" : "钉"
        }
        pinButton.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor
    }

    @objc private func closeClicked() {
        dismiss(restorePreviousApp: true)
    }

    @objc private func openSettingsClicked() {
        dismiss(restorePreviousApp: false)
        onOpenSettings?()
    }

    // MARK: - Layout & Positioning

    private func computeSourceHeight() -> CGFloat {
        guard let lm = sourceTextView.layoutManager, let tc = sourceTextView.textContainer else {
            return 48
        }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc).height + sourceTextView.textContainerInset.height * 2 + 8
        return min(max(ceil(used), 44), 112)
    }

    private func computeResultHeight() -> CGFloat {
        let trailingInset = abs(resultScrollTrailingConstraint.constant)
        let textWidth = max(180, panelWidth - 25 - trailingInset - 8)
        if let lm = resultTextView.layoutManager, let tc = resultTextView.textContainer {
            tc.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc).height + resultTextView.textContainerInset.height * 2 + 8
            return min(max(ceil(used), 48), 240)
        }
        let resRect = (resultTextView.string as NSString).boundingRect(
            with: NSSize(width: textWidth, height: 240),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium)]
        )
        return min(max(ceil(resRect.height) + 18, 48), 240)
    }

    private func computeDesiredHeight() -> CGFloat {
        let srcH = computeSourceHeight()
        let resH = computeResultHeight()
        sourceHeightConstraint.constant = srcH
        resultHeightConstraint.constant = resH
        // top(9) + header(24) + gap(8) + srcH + gap(6) + actionBar(22) + gap(5) + div(1) + gap(5) + resH + gap(5) + div(1) + footer(25)
        return 111 + srcH + resH
    }

    private func popupFrame(for size: NSSize, near point: NSPoint) -> NSRect {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 12, dy: 12)

        var x = point.x - size.width * 0.25
        var y = point.y - size.height - 16
        if y < visible.minY {
            y = point.y + 18
        }
        x = max(visible.minX, min(x, visible.maxX - size.width))
        y = max(visible.minY, min(y, visible.maxY - size.height))
        return NSRect(x: round(x), y: round(y), width: size.width, height: size.height)
    }

    private func resizeKeepingTopAnchored() {
        let newHeight = computeDesiredHeight()
        var frame = panel.frame
        let delta = newHeight - frame.height
        guard abs(delta) > 0.5 else { return }

        frame.origin.y -= delta
        frame.size.height = newHeight
        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
            if frame.minY < visible.minY {
                frame.origin.y = visible.minY
            }
            if frame.maxY > visible.maxY {
                frame.origin.y = visible.maxY - frame.height
            }
        }
        panel.setFrame(frame, display: true, animate: false)
    }
}
