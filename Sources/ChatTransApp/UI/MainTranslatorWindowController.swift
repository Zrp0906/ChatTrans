import Carbon
import Cocoa
import TransCore

/// Main window supporting standard manual-input translation with selectable languages,
/// quick toggles for background typing-staging & selection-translation modes, and full keyboard shortcuts.
@MainActor
public final class MainTranslatorWindowController: NSObject, NSWindowDelegate {
    private var window: MainTranslatorWindow?
    private let rootView = NSView()

    // Top toolbar controls
    private let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let swapButton = NSButton(title: "", target: nil, action: nil)
    private let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stagingToggleButton = NSButton(title: "", target: nil, action: nil)
    private let selectionToggleButton = NSButton(title: "", target: nil, action: nil)
    private let settingsButton = NSButton(title: "", target: nil, action: nil)

    // Left card (Source input)
    private let sourceCard = NSView()
    private let sourceHeaderLabel = NSTextField(labelWithString: "原文")
    private let charCountLabel = NSTextField(labelWithString: "0 字")
    private let clearButton = NSButton(title: "清空", target: nil, action: nil)
    private let sourceScrollView = NSScrollView()
    private let sourceTextView = PopupSourceTextView.make(frame: NSRect(x: 0, y: 0, width: 290, height: 260))
    private let sourcePlaceholderLabel = NSTextField(labelWithString: "输入或粘贴要翻译的文本，按 Enter / ⌘Enter 翻译...")
    private let sourceFooterHint = NSTextField(labelWithString: "Enter 翻译 · ⇧Enter 换行 · ⌘K 清空")
    private let translateButton = NSButton(title: "翻译", target: nil, action: nil)

    // Right card (Translated output)
    private let resultCard = NSView()
    private let resultHeaderLabel = NSTextField(labelWithString: "译文")
    private let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let detectedLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let copyButton = NSButton(title: "复制译文", target: nil, action: nil)
    private let resultScrollView = NSScrollView()
    private let resultTextView = NSTextView()
    private let fixKeyButton = NSButton(title: "前往设置配置翻译密钥", target: nil, action: nil)
    private let resultFooterHint = NSTextField(labelWithString: "⌘C 复制译文 · Esc 关闭窗口 · 关闭后仍在菜单栏运行")

    private let sourceLanguages: [DeepLLanguage] = DeepLLanguage.allCases
    private let targetLanguages: [DeepLLanguage] = DeepLLanguage.targetLanguages
    private let engines: [TranslationEngine] = TranslationEngine.allCases
    private var selectedSource: DeepLLanguage = .auto
    private var selectedTarget: DeepLLanguage = .en
    private var activeEngine: TranslationEngine = ConfigStore.shared.config.activeEngine
    private var lastDetectedLanguage: DeepLLanguage?

    private var currentTranslatedText = ""
    private var translationTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0
    private var configObserverID: UUID?
    private var previousApp: NSRunningApplication?

    public var onToggleTranslationMode: (() -> Void)?
    public var onToggleSelectionTranslate: (() -> Void)?
    public var onOpenSettings: (() -> Void)?

    public override init() {
        super.init()
        configObserverID = ConfigStore.shared.addObserver { [weak self] cfg in
            Task { @MainActor [weak self] in
                self?.applyConfig(cfg)
            }
        }
    }

    deinit {
        if let id = configObserverID {
            ConfigStore.shared.removeObserver(id)
        }
    }

    public var isKeyWindow: Bool {
        window?.isKeyWindow == true
    }

    public var isVisible: Bool {
        window?.isVisible == true
    }

    /// Prevents floating panels on another Space from yanking macOS back to this window's Space on `NSApp.activate`.
    public func hideIfNotOnActiveSpace() {
        guard let win = window, win.isVisible, !win.isOnActiveSpace else { return }
        win.orderOut(nil)
    }

    /// Pop up the main translator window to the very front on the active Space and focus the input box.
    public func show() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }
        if window == nil {
            buildWindow()
        }
        applyConfig(ConfigStore.shared.config)
        guard let win = window else { return }
        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(sourceTextView)
        DispatchQueue.main.async { [weak self] in
            guard let self, let win = self.window, win.isVisible else { return }
            NSApp.activate(ignoringOtherApps: true)
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(self.sourceTextView)
        }
    }

    public func closeWindow(restorePreviousApp: Bool = false) {
        window?.orderOut(nil)
        if restorePreviousApp, let app = previousApp, !app.isTerminated {
            TextInjector.activateApp(app)
        }
    }

    // MARK: - Window Construction

    private func buildWindow() {
        let win = MainTranslatorWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 440),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "ChatTrans 翻译"
        win.minSize = NSSize(width: 580, height: 340)
        win.center()
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.delegate = self

        win.onEscapePressed = { [weak self] in
            self?.closeWindow(restorePreviousApp: true)
        }
        win.onRetranslateShortcut = { [weak self] in
            self?.performTranslation(bypassCache: true)
        }
        win.onClearShortcut = { [weak self] in
            self?.clearAll()
        }
        win.onCycleEngineShortcut = { [weak self] in
            self?.cycleEngine()
        }
        win.onCopyResultShortcut = { [weak self] in
            guard let self else { return false }
            if self.window?.firstResponder === self.sourceTextView,
               self.sourceTextView.selectedRange().length > 0 {
                return false
            }
            if self.window?.firstResponder === self.resultTextView,
               self.resultTextView.selectedRange().length > 0 {
                return false
            }
            guard !self.currentTranslatedText.isEmpty else { return false }
            self.copyTranslation()
            return true
        }

        rootView.wantsLayer = true
        win.contentView = rootView
        self.window = win

        setupToolbar()
        setupCards()
        bindTextView()
        syncLanguagePopups()
        applyConfig(ConfigStore.shared.config)
    }

    private func setupToolbar() {
        let toolbar = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        configureLanguagePopup(sourcePopup, languages: sourceLanguages, action: #selector(sourceLanguageChanged))
        configureLanguagePopup(targetPopup, languages: targetLanguages, action: #selector(targetLanguageChanged))

        swapButton.bezelStyle = .recessed
        swapButton.isBordered = true
        if let img = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "互换语言") {
            swapButton.image = img
            swapButton.imagePosition = .imageOnly
        } else {
            swapButton.title = "⇄"
        }
        swapButton.target = self
        swapButton.action = #selector(swapLanguagesClicked)
        swapButton.toolTip = "互换源语言与目标语言"
        swapButton.translatesAutoresizingMaskIntoConstraints = false

        stagingToggleButton.bezelStyle = .recessed
        stagingToggleButton.isBordered = true
        stagingToggleButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        stagingToggleButton.target = self
        stagingToggleButton.action = #selector(stagingToggleClicked)
        stagingToggleButton.toolTip = "点击一键开启/关闭聊天打字暂存区"
        stagingToggleButton.translatesAutoresizingMaskIntoConstraints = false

        selectionToggleButton.bezelStyle = .recessed
        selectionToggleButton.isBordered = true
        selectionToggleButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        selectionToggleButton.target = self
        selectionToggleButton.action = #selector(selectionToggleClicked)
        selectionToggleButton.toolTip = "点击一键开启/关闭划词翻译"
        selectionToggleButton.translatesAutoresizingMaskIntoConstraints = false

        settingsButton.bezelStyle = .recessed
        settingsButton.isBordered = true
        if let gear = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "偏好设置") {
            settingsButton.image = gear
            settingsButton.imagePosition = .imageOnly
        } else {
            settingsButton.title = "⚙"
        }
        settingsButton.target = self
        settingsButton.action = #selector(settingsClicked)
        settingsButton.toolTip = "偏好设置（⌘,）"
        settingsButton.translatesAutoresizingMaskIntoConstraints = false

        toolbar.addSubview(sourcePopup)
        toolbar.addSubview(swapButton)
        toolbar.addSubview(targetPopup)
        toolbar.addSubview(stagingToggleButton)
        toolbar.addSubview(selectionToggleButton)
        toolbar.addSubview(settingsButton)
        rootView.addSubview(toolbar)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 12),
            toolbar.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 16),
            toolbar.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -16),
            toolbar.heightAnchor.constraint(equalToConstant: 28),

            sourcePopup.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            sourcePopup.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            sourcePopup.heightAnchor.constraint(equalToConstant: 26),

            swapButton.leadingAnchor.constraint(equalTo: sourcePopup.trailingAnchor, constant: 6),
            swapButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            swapButton.widthAnchor.constraint(equalToConstant: 28),
            swapButton.heightAnchor.constraint(equalToConstant: 24),

            targetPopup.leadingAnchor.constraint(equalTo: swapButton.trailingAnchor, constant: 6),
            targetPopup.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            targetPopup.heightAnchor.constraint(equalToConstant: 26),

            settingsButton.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            settingsButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 28),
            settingsButton.heightAnchor.constraint(equalToConstant: 24),

            selectionToggleButton.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -6),
            selectionToggleButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            selectionToggleButton.heightAnchor.constraint(equalToConstant: 24),

            stagingToggleButton.trailingAnchor.constraint(equalTo: selectionToggleButton.leadingAnchor, constant: -6),
            stagingToggleButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            stagingToggleButton.heightAnchor.constraint(equalToConstant: 24)
        ])

        // Keep toolbar anchor reference via tag
        toolbar.identifier = NSUserInterfaceItemIdentifier("MainToolbar")
    }

    private func setupCards() {
        guard let toolbar = rootView.subviews.first(where: { $0.identifier?.rawValue == "MainToolbar" }) else {
            return
        }

        styleCard(sourceCard)
        styleCard(resultCard)
        rootView.addSubview(sourceCard)
        rootView.addSubview(resultCard)

        // --- Source Card ---
        sourceHeaderLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        sourceHeaderLabel.textColor = .secondaryLabelColor
        sourceHeaderLabel.translatesAutoresizingMaskIntoConstraints = false

        charCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        charCountLabel.textColor = .tertiaryLabelColor
        charCountLabel.translatesAutoresizingMaskIntoConstraints = false

        clearButton.bezelStyle = .inline
        clearButton.isBordered = false
        clearButton.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        clearButton.contentTintColor = .secondaryLabelColor
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.translatesAutoresizingMaskIntoConstraints = false

        let sourceTopDiv = NSBox()
        sourceTopDiv.boxType = .separator
        sourceTopDiv.translatesAutoresizingMaskIntoConstraints = false

        sourceTextView.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        sourceTextView.textContainerInset = NSSize(width: 6, height: 8)

        sourceScrollView.translatesAutoresizingMaskIntoConstraints = false
        sourceScrollView.drawsBackground = false
        sourceScrollView.borderType = .noBorder
        sourceScrollView.hasVerticalScroller = true
        sourceScrollView.autohidesScrollers = true
        sourceScrollView.documentView = sourceTextView

        sourcePlaceholderLabel.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        sourcePlaceholderLabel.textColor = .placeholderTextColor
        sourcePlaceholderLabel.lineBreakMode = .byWordWrapping
        sourcePlaceholderLabel.maximumNumberOfLines = 2
        sourcePlaceholderLabel.translatesAutoresizingMaskIntoConstraints = false

        let sourceBotDiv = NSBox()
        sourceBotDiv.boxType = .separator
        sourceBotDiv.translatesAutoresizingMaskIntoConstraints = false

        sourceFooterHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        sourceFooterHint.textColor = .tertiaryLabelColor
        sourceFooterHint.translatesAutoresizingMaskIntoConstraints = false

        translateButton.bezelStyle = .rounded
        translateButton.keyEquivalent = ""
        translateButton.controlSize = .regular
        translateButton.contentTintColor = .controlAccentColor
        translateButton.target = self
        translateButton.action = #selector(translateClicked)
        translateButton.translatesAutoresizingMaskIntoConstraints = false

        sourceCard.addSubview(sourceHeaderLabel)
        sourceCard.addSubview(charCountLabel)
        sourceCard.addSubview(clearButton)
        sourceCard.addSubview(sourceTopDiv)
        // Add placeholder behind transparent scrollView so clicking empty input always focuses sourceTextView!
        sourceCard.addSubview(sourcePlaceholderLabel)
        sourceCard.addSubview(sourceScrollView)
        sourceCard.addSubview(sourceBotDiv)
        sourceCard.addSubview(sourceFooterHint)
        sourceCard.addSubview(translateButton)

        // --- Result Card ---
        resultHeaderLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        resultHeaderLabel.textColor = .secondaryLabelColor
        resultHeaderLabel.translatesAutoresizingMaskIntoConstraints = false

        enginePopup.controlSize = .small
        enginePopup.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        enginePopup.bezelStyle = .recessed
        enginePopup.isBordered = true
        enginePopup.removeAllItems()
        for engine in engines {
            enginePopup.addItem(withTitle: engine.shortName)
        }
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        enginePopup.toolTip = "切换翻译引擎（DeepL / 有道，快捷键 ⌘E）"
        enginePopup.translatesAutoresizingMaskIntoConstraints = false

        detectedLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detectedLabel.textColor = .tertiaryLabelColor
        detectedLabel.lineBreakMode = .byTruncatingTail
        detectedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detectedLabel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        metaLabel.textColor = .tertiaryLabelColor
        metaLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        copyButton.bezelStyle = .recessed
        copyButton.isBordered = true
        copyButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        copyButton.target = self
        copyButton.action = #selector(copyClicked)
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        let resultTopDiv = NSBox()
        resultTopDiv.boxType = .separator
        resultTopDiv.translatesAutoresizingMaskIntoConstraints = false

        resultTextView.isEditable = false
        resultTextView.isSelectable = true
        resultTextView.drawsBackground = false
        resultTextView.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        resultTextView.textColor = .labelColor
        resultTextView.textContainerInset = NSSize(width: 6, height: 8)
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
        fixKeyButton.target = self
        fixKeyButton.action = #selector(settingsClicked)
        fixKeyButton.isHidden = true
        fixKeyButton.translatesAutoresizingMaskIntoConstraints = false

        let resultBotDiv = NSBox()
        resultBotDiv.boxType = .separator
        resultBotDiv.translatesAutoresizingMaskIntoConstraints = false

        resultFooterHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        resultFooterHint.textColor = .tertiaryLabelColor
        resultFooterHint.lineBreakMode = .byTruncatingTail
        resultFooterHint.translatesAutoresizingMaskIntoConstraints = false

        resultCard.addSubview(resultHeaderLabel)
        resultCard.addSubview(enginePopup)
        resultCard.addSubview(detectedLabel)
        resultCard.addSubview(metaLabel)
        resultCard.addSubview(spinner)
        resultCard.addSubview(copyButton)
        resultCard.addSubview(resultTopDiv)
        resultCard.addSubview(resultScrollView)
        resultCard.addSubview(fixKeyButton)
        resultCard.addSubview(resultBotDiv)
        resultCard.addSubview(resultFooterHint)

        NSLayoutConstraint.activate([
            // Equal two-column cards
            sourceCard.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12),
            sourceCard.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 16),
            sourceCard.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -16),

            resultCard.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12),
            resultCard.leadingAnchor.constraint(equalTo: sourceCard.trailingAnchor, constant: 12),
            resultCard.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -16),
            resultCard.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -16),
            resultCard.widthAnchor.constraint(equalTo: sourceCard.widthAnchor),

            // Source card internals
            sourceHeaderLabel.topAnchor.constraint(equalTo: sourceCard.topAnchor, constant: 10),
            sourceHeaderLabel.leadingAnchor.constraint(equalTo: sourceCard.leadingAnchor, constant: 12),

            charCountLabel.leadingAnchor.constraint(equalTo: sourceHeaderLabel.trailingAnchor, constant: 8),
            charCountLabel.centerYAnchor.constraint(equalTo: sourceHeaderLabel.centerYAnchor),

            clearButton.trailingAnchor.constraint(equalTo: sourceCard.trailingAnchor, constant: -10),
            clearButton.centerYAnchor.constraint(equalTo: sourceHeaderLabel.centerYAnchor),

            sourceTopDiv.topAnchor.constraint(equalTo: sourceHeaderLabel.bottomAnchor, constant: 8),
            sourceTopDiv.leadingAnchor.constraint(equalTo: sourceCard.leadingAnchor, constant: 10),
            sourceTopDiv.trailingAnchor.constraint(equalTo: sourceCard.trailingAnchor, constant: -10),

            sourceScrollView.topAnchor.constraint(equalTo: sourceTopDiv.bottomAnchor, constant: 4),
            sourceScrollView.leadingAnchor.constraint(equalTo: sourceCard.leadingAnchor, constant: 6),
            sourceScrollView.trailingAnchor.constraint(equalTo: sourceCard.trailingAnchor, constant: -6),
            sourceScrollView.bottomAnchor.constraint(equalTo: sourceBotDiv.topAnchor, constant: -4),

            sourcePlaceholderLabel.topAnchor.constraint(equalTo: sourceScrollView.topAnchor, constant: 9),
            sourcePlaceholderLabel.leadingAnchor.constraint(equalTo: sourceScrollView.leadingAnchor, constant: 12),
            sourcePlaceholderLabel.trailingAnchor.constraint(equalTo: sourceScrollView.trailingAnchor, constant: -12),

            sourceBotDiv.bottomAnchor.constraint(equalTo: sourceCard.bottomAnchor, constant: -40),
            sourceBotDiv.leadingAnchor.constraint(equalTo: sourceCard.leadingAnchor, constant: 10),
            sourceBotDiv.trailingAnchor.constraint(equalTo: sourceCard.trailingAnchor, constant: -10),

            sourceFooterHint.leadingAnchor.constraint(equalTo: sourceCard.leadingAnchor, constant: 12),
            sourceFooterHint.centerYAnchor.constraint(equalTo: translateButton.centerYAnchor),
            sourceFooterHint.trailingAnchor.constraint(lessThanOrEqualTo: translateButton.leadingAnchor, constant: -8),

            translateButton.trailingAnchor.constraint(equalTo: sourceCard.trailingAnchor, constant: -10),
            translateButton.bottomAnchor.constraint(equalTo: sourceCard.bottomAnchor, constant: -8),

            // Result card internals
            resultHeaderLabel.topAnchor.constraint(equalTo: resultCard.topAnchor, constant: 10),
            resultHeaderLabel.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor, constant: 12),

            enginePopup.leadingAnchor.constraint(equalTo: resultHeaderLabel.trailingAnchor, constant: 8),
            enginePopup.centerYAnchor.constraint(equalTo: resultHeaderLabel.centerYAnchor),
            enginePopup.heightAnchor.constraint(equalToConstant: 21),

            detectedLabel.leadingAnchor.constraint(equalTo: enginePopup.trailingAnchor, constant: 6),
            detectedLabel.centerYAnchor.constraint(equalTo: resultHeaderLabel.centerYAnchor),

            metaLabel.leadingAnchor.constraint(equalTo: detectedLabel.trailingAnchor, constant: 6),
            metaLabel.centerYAnchor.constraint(equalTo: resultHeaderLabel.centerYAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -6),

            spinner.leadingAnchor.constraint(equalTo: detectedLabel.trailingAnchor, constant: 6),
            spinner.centerYAnchor.constraint(equalTo: resultHeaderLabel.centerYAnchor),

            copyButton.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor, constant: -10),
            copyButton.centerYAnchor.constraint(equalTo: resultHeaderLabel.centerYAnchor),
            copyButton.heightAnchor.constraint(equalToConstant: 20),

            resultTopDiv.topAnchor.constraint(equalTo: resultHeaderLabel.bottomAnchor, constant: 8),
            resultTopDiv.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor, constant: 10),
            resultTopDiv.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor, constant: -10),

            resultScrollView.topAnchor.constraint(equalTo: resultTopDiv.bottomAnchor, constant: 4),
            resultScrollView.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor, constant: 6),
            resultScrollView.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor, constant: -6),
            resultScrollView.bottomAnchor.constraint(equalTo: resultBotDiv.topAnchor, constant: -4),

            fixKeyButton.centerXAnchor.constraint(equalTo: resultScrollView.centerXAnchor),
            fixKeyButton.centerYAnchor.constraint(equalTo: resultScrollView.centerYAnchor, constant: 24),

            resultBotDiv.bottomAnchor.constraint(equalTo: resultCard.bottomAnchor, constant: -40),
            resultBotDiv.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor, constant: 10),
            resultBotDiv.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor, constant: -10),

            resultFooterHint.leadingAnchor.constraint(equalTo: resultCard.leadingAnchor, constant: 12),
            resultFooterHint.trailingAnchor.constraint(equalTo: resultCard.trailingAnchor, constant: -12),
            resultFooterHint.bottomAnchor.constraint(equalTo: resultCard.bottomAnchor, constant: -12)
        ])
    }

    private func styleCard(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        view.layer?.cornerRadius = 10
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        view.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureLanguagePopup(_ popup: NSPopUpButton, languages: [DeepLLanguage], action: Selector) {
        popup.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        popup.removeAllItems()
        for lang in languages {
            popup.addItem(withTitle: lang.displayName)
        }
        popup.target = self
        popup.action = action
        popup.translatesAutoresizingMaskIntoConstraints = false
    }

    private func bindTextView() {
        sourceTextView.onTranslateRequested = { [weak self] in
            self?.performTranslation(bypassCache: false)
        }
        sourceTextView.onTextChanged = { [weak self] text in
            self?.updateSourceMetadata(text)
        }
        // Pressing Escape (when IME is not composing) closes the main translator window cleanly
        sourceTextView.onEscapePressed = { [weak self] in
            self?.closeWindow(restorePreviousApp: true)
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

    private func applyConfig(_ cfg: AppConfig) {
        sourceTextView.confirmKey = cfg.confirmKey
        activeEngine = cfg.activeEngine
        if let eIdx = engines.firstIndex(of: cfg.activeEngine) {
            enginePopup.selectItem(at: eIdx)
        }

        stagingToggleButton.title = cfg.isTranslationModeEnabled ? "● 打字暂存: 开" : "○ 打字暂存: 关"
        stagingToggleButton.contentTintColor = cfg.isTranslationModeEnabled ? .systemGreen : .secondaryLabelColor

        selectionToggleButton.title = cfg.isSelectionTranslateEnabled ? "● 划词: 开" : "○ 划词: 关"
        selectionToggleButton.contentTintColor = cfg.isSelectionTranslateEnabled ? .controlAccentColor : .secondaryLabelColor

        if !cfg.isEngineConfigured(activeEngine) && currentTranslatedText.isEmpty {
            resultTextView.textColor = .secondaryLabelColor
            resultTextView.string = "尚未配置 \(activeEngine.displayName) 密钥，请点击下方按钮前往设置。"
            fixKeyButton.isHidden = false
        } else if cfg.isEngineConfigured(activeEngine) && !fixKeyButton.isHidden {
            fixKeyButton.isHidden = true
            if currentTranslatedText.isEmpty {
                resultTextView.string = ""
            }
        }
    }

    private func updateSourceMetadata(_ text: String) {
        let count = text.count
        charCountLabel.stringValue = "\(count) 字"
        sourcePlaceholderLabel.isHidden = !text.isEmpty
    }

    // MARK: - Translation Execution

    private func performTranslation(bypassCache: Bool) {
        let text = sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            translationTask?.cancel()
            requestGeneration &+= 1
            spinner.stopAnimation(nil)
            currentTranslatedText = ""
            lastDetectedLanguage = nil
            resultTextView.string = ""
            metaLabel.stringValue = ""
            detectedLabel.stringValue = ""
            return
        }

        translationTask?.cancel()
        requestGeneration &+= 1
        let gen = requestGeneration
        currentTranslatedText = ""
        lastDetectedLanguage = nil
        copyButton.title = "复制译文"
        fixKeyButton.isHidden = true
        metaLabel.stringValue = ""
        if let eIdx = engines.firstIndex(of: activeEngine) {
            enginePopup.selectItem(at: eIdx)
        }
        detectedLabel.stringValue = "翻译中..."
        resultTextView.textColor = .secondaryLabelColor
        resultTextView.string = "正在翻译..."
        spinner.startAnimation(nil)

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
                    self.detectedLabel.stringValue = "识别为\(detected.displayName)"
                } else {
                    self.detectedLabel.stringValue = ""
                }
                self.metaLabel.stringValue = output.fromCache ? "⚡ 缓存" : "\(output.latencyMs)ms"
                self.renderResult(output)
                self.fixKeyButton.isHidden = true
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.requestGeneration == gen else { return }
                self.spinner.stopAnimation(nil)
                self.currentTranslatedText = ""
                self.detectedLabel.stringValue = ""
                self.resultTextView.textColor = .systemOrange
                self.resultTextView.string = error.localizedDescription
                self.fixKeyButton.isHidden = ConfigStore.shared.config.isEngineConfigured(engine)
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
                    .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            ))
        }
        resultTextView.textStorage?.setAttributedString(attributed)
    }

    private func clearAll() {
        translationTask?.cancel()
        requestGeneration &+= 1
        spinner.stopAnimation(nil)
        sourceTextView.string = ""
        resultTextView.string = ""
        currentTranslatedText = ""
        lastDetectedLanguage = nil
        metaLabel.stringValue = ""
        detectedLabel.stringValue = ""
        updateSourceMetadata("")
        window?.makeFirstResponder(sourceTextView)
    }

    private func copyTranslation() {
        guard !currentTranslatedText.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(currentTranslatedText, forType: .string)
        copyButton.title = "已复制 ✓"
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.copyButton.title = "复制译文"
        }
    }

    // MARK: - Actions

    @objc private func sourceLanguageChanged() {
        let idx = sourcePopup.indexOfSelectedItem
        guard idx >= 0 && idx < sourceLanguages.count else { return }
        selectedSource = sourceLanguages[idx]
        if !sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            performTranslation(bypassCache: false)
        }
        window?.makeFirstResponder(sourceTextView)
    }

    @objc private func targetLanguageChanged() {
        let idx = targetPopup.indexOfSelectedItem
        guard idx >= 0 && idx < targetLanguages.count else { return }
        selectedTarget = targetLanguages[idx]
        if !sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            performTranslation(bypassCache: false)
        }
        window?.makeFirstResponder(sourceTextView)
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

        if !currentTranslatedText.isEmpty {
            sourceTextView.string = currentTranslatedText
            updateSourceMetadata(currentTranslatedText)
            sourceTextView.setSelectedRange(NSRange(location: (currentTranslatedText as NSString).length, length: 0))
            performTranslation(bypassCache: false)
        } else if !sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            performTranslation(bypassCache: false)
        }
        window?.makeFirstResponder(sourceTextView)
    }

    @objc private func engineChanged() {
        let idx = enginePopup.indexOfSelectedItem
        guard idx >= 0 && idx < engines.count else { return }
        let chosen = engines[idx]
        ConfigStore.shared.update { $0.activeEngine = chosen }
        activeEngine = chosen
        if !sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            performTranslation(bypassCache: false)
        }
        window?.makeFirstResponder(sourceTextView)
    }

    private func cycleEngine() {
        let next = activeEngine.next
        ConfigStore.shared.update { $0.activeEngine = next }
        activeEngine = next
        if let eIdx = engines.firstIndex(of: next) {
            enginePopup.selectItem(at: eIdx)
        }
        if !sourceTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            performTranslation(bypassCache: false)
        }
        window?.makeFirstResponder(sourceTextView)
    }

    @objc private func translateClicked() {
        performTranslation(bypassCache: false)
        window?.makeFirstResponder(sourceTextView)
    }

    @objc private func clearClicked() {
        clearAll()
    }

    @objc private func copyClicked() {
        copyTranslation()
    }

    @objc private func stagingToggleClicked() {
        onToggleTranslationMode?()
    }

    @objc private func selectionToggleClicked() {
        onToggleSelectionTranslate?()
    }

    @objc private func settingsClicked() {
        onOpenSettings?()
    }
}

final class MainTranslatorWindow: NSWindow {
    var onEscapePressed: (() -> Void)?
    var onRetranslateShortcut: (() -> Void)?
    var onClearShortcut: (() -> Void)?
    var onCycleEngineShortcut: (() -> Void)?
    var onCopyResultShortcut: (() -> Bool)?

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
        if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "k" {
            onClearShortcut?()
            return true
        }
        if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "c" {
            if onCopyResultShortcut?() == true {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
