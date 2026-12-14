import Cocoa
import TransCore

/// Borderless floating panel that receives keyboard focus while the user is actively typing.
final class StagingPanel: NSPanel {
    /// Quick target-language switch shortcuts ⌘1...⌘6 inside the staging bar.
    var onQuickLanguageIndex: ((Int) -> Void)?
    /// Quick engine cycle shortcut ⌘E inside the staging bar.
    var onCycleEngine: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == [.command], let ch = event.charactersIgnoringModifiers?.lowercased() {
            if let digit = Int(ch), (1...6).contains(digit) {
                onQuickLanguageIndex?(digit - 1)
                return true
            }
            if ch == "e" {
                onCycleEngine?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Manages the floating 2-step staging bar:
/// - Hidden whenever the user is NOT typing (zero visual clutter)
/// - Pops up instantaneously right above the active chat input box when typing begins
/// - Hides immediately after confirming/inserting, clearing text to empty, pressing Esc, or clicking elsewhere
@MainActor
public final class StagingPanelController: NSObject, NSWindowDelegate {
    private let panel: StagingPanel
    private let visualEffect = NSVisualEffectView()
    private let textView = StagingTextView.make(frame: NSRect(x: 0, y: 0, width: 416, height: 36))
    private let scrollView = NSScrollView()

    // Header elements
    private let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let arrowLabel = NSTextField(labelWithString: "→")
    private let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let modeButton = NSButton(title: "", target: nil, action: nil)
    private let powerButton = NSButton(title: "", target: nil, action: nil)
    private let settingsButton = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()

    // Preview / Error section
    private let previewDivider = NSBox()
    private let previewContainer = NSView()
    private let accentBar = NSView()
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let fixKeyButton = NSButton(title: "去配置密钥", target: nil, action: nil)

    // Footer hints
    private let footerDivider = NSBox()
    private let hintLabel = NSTextField(labelWithString: "")
    private let axWarningButton = NSButton(title: "需开启辅助功能", target: nil, action: nil)

    // Dynamic layout constraints
    private var scrollHeightConstraint: NSLayoutConstraint!
    private var previewContainerHeightConstraint: NSLayoutConstraint!
    private var previewLabelTrailingConstraint: NSLayoutConstraint!

    private let panelWidth: CGFloat = 504
    private let sourceLanguages: [DeepLLanguage] = DeepLLanguage.allCases
    private let targetLanguages: [DeepLLanguage] = DeepLLanguage.targetLanguages
    private let engines: [TranslationEngine] = TranslationEngine.allCases
    private let quickTargetLanguages: [DeepLLanguage] = [.en, .ja, .ko, .fr, .de, .zhHans]

    private var stateMachine = StagingStateMachine()
    private var translationTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var emptyDismissTask: Task<Void, Never>?
    private var handoffTimeoutTask: Task<Void, Never>?
    private var keyReplayTask: Task<Void, Never>?
    private var popupCloseTask: Task<Void, Never>?

    private var previousApp: NSRunningApplication?
    private var hasReceivedContentInSession = false
    private var needsInitialKeyReplay = false
    public private(set) var isInjecting = false
    private var isOpeningSettings = false
    private var isOpeningPopupMenu = false
    private var configObserverID: UUID?

    /// Fired right after StagingTextView becomes key & ready to receive replayed initial keystrokes.
    public var onReadyForKeyReplay: (() -> Void)?
    /// Fired if staging bar failed to become key within timeout so TypingInterceptTap aborts handoff cleanly.
    public var onCancelHandoff: (() -> Void)?
    /// Fired whenever staging bar visibility changes (so AppDelegate can arm/disarm TypingInterceptTap).
    public var onVisibilityChanged: ((_ isVisible: Bool) -> Void)?
    public var onInjectionCompleted: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onDisableTranslationMode: (() -> Void)?

    public override init() {
        self.panel = StagingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 504, height: 118),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        setupPanel()
        setupViews()
        bindHandlers()
        applyConfig(ConfigStore.shared.config)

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
        NotificationCenter.default.removeObserver(self)
    }

    public var isVisible: Bool {
        panel.isVisible
    }

    /// Pop up the staging bar right above the focused chat input box when the user starts typing or summons manually.
    public func presentForTyping(
        targetApp: NSRunningApplication?,
        anchor: CaretLocator.Anchor,
        expectKeyReplay: Bool = true
    ) {
        if let targetApp, targetApp.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = targetApp
        }

        translationTask?.cancel()
        translationTask = nil
        emptyDismissTask?.cancel()
        emptyDismissTask = nil
        handoffTimeoutTask?.cancel()
        handoffTimeoutTask = nil
        keyReplayTask?.cancel()
        keyReplayTask = nil
        sessionGeneration &+= 1
        let sessionGen = sessionGeneration

        stateMachine.reset()
        textView.string = ""
        hasReceivedContentInSession = false
        needsInitialKeyReplay = expectKeyReplay
        isOpeningSettings = false

        applyConfig(ConfigStore.shared.config)
        renderState()

        let targetHeight = computeDesiredHeight()
        let frame = CaretLocator.panelFrame(
            for: NSSize(width: panelWidth, height: targetHeight),
            anchor: anchor
        )
        panel.alphaValue = 1.0
        visualEffect.state = .active
        panel.setFrame(frame, display: true)

        onVisibilityChanged?(true)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)

        guard expectKeyReplay else { return }

        // Fallback safety timeout if windowDidBecomeKey never fires (never races with windowDidBecomeKey's 15ms TSM delay!)
        handoffTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self, self.sessionGeneration == sessionGen,
                  self.needsInitialKeyReplay, self.panel.isVisible else { return }
            if self.panel.isKeyWindow && self.keyReplayTask == nil {
                self.triggerInitialKeyReplayIfNeeded()
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, self.sessionGeneration == sessionGen,
                  self.needsInitialKeyReplay else { return }
            if self.panel.isKeyWindow {
                self.triggerInitialKeyReplayIfNeeded()
                return
            }
            self.needsInitialKeyReplay = false
            self.onCancelHandoff?()
            if !self.panel.isKeyWindow {
                self.dismiss(restorePreviousApp: false)
            }
        }
    }

    /// Hide the staging bar immediately and optionally restore focus back to the underlying chat app.
    public func dismiss(restorePreviousApp: Bool) {
        translationTask?.cancel()
        translationTask = nil
        requestGeneration &+= 1
        sessionGeneration &+= 1
        emptyDismissTask?.cancel()
        emptyDismissTask = nil
        handoffTimeoutTask?.cancel()
        handoffTimeoutTask = nil
        keyReplayTask?.cancel()
        keyReplayTask = nil

        stateMachine.reset()
        textView.string = ""
        hasReceivedContentInSession = false
        needsInitialKeyReplay = false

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

    private func triggerInitialKeyReplayIfNeeded() {
        guard needsInitialKeyReplay, panel.isVisible, panel.isKeyWindow else { return }
        needsInitialKeyReplay = false
        handoffTimeoutTask?.cancel()
        handoffTimeoutTask = nil
        keyReplayTask = nil
        panel.makeFirstResponder(textView)
        onReadyForKeyReplay?()
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        if needsInitialKeyReplay {
            let sessionGen = sessionGeneration
            keyReplayTask?.cancel()
            // Tiny 15ms delay ensures AppKit's TSM input context is fully attached to StagingTextView before replaying
            keyReplayTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000)
                guard !Task.isCancelled, let self, self.sessionGeneration == sessionGen else { return }
                self.triggerInitialKeyReplayIfNeeded()
            }
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard panel.isVisible, !isInjecting, !isOpeningSettings, !isOpeningPopupMenu else { return }
        dismiss(restorePreviousApp: false)
    }

    // MARK: - Setup UI

    private func setupPanel() {
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .none
        panel.onQuickLanguageIndex = { [weak self] idx in
            guard let self, idx >= 0 && idx < self.quickTargetLanguages.count else { return }
            let target = self.quickTargetLanguages[idx]
            ConfigStore.shared.update { $0.stagingTargetLanguage = target }
            self.retranslateIfShowingResult()
        }
        panel.onCycleEngine = { [weak self] in
            self?.cycleEngine()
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

        // Header bar
        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false

        configureLanguagePopup(sourcePopup, languages: sourceLanguages, action: #selector(sourceLanguageChanged))
        configureLanguagePopup(targetPopup, languages: targetLanguages, action: #selector(targetLanguageChanged))

        arrowLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        arrowLabel.textColor = .tertiaryLabelColor
        arrowLabel.translatesAutoresizingMaskIntoConstraints = false

        configureEnginePopup(enginePopup, action: #selector(engineChanged))

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        modeButton.bezelStyle = .recessed
        modeButton.isBordered = true
        modeButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        modeButton.target = self
        modeButton.action = #selector(toggleDeliveryMode)
        modeButton.toolTip = "点击切换「仅填入聊天栏」或「填入并自动发送」"
        modeButton.translatesAutoresizingMaskIntoConstraints = false

        powerButton.bezelStyle = .inline
        powerButton.isBordered = false
        if let power = NSImage(systemSymbolName: "power", accessibilityDescription: "关闭翻译模式") {
            powerButton.image = power
            powerButton.imagePosition = .imageOnly
        } else {
            powerButton.title = "关"
        }
        powerButton.contentTintColor = .systemGreen
        powerButton.target = self
        powerButton.action = #selector(disableModeClicked)
        powerButton.toolTip = "关闭翻译模式，恢复正常输入法"
        powerButton.translatesAutoresizingMaskIntoConstraints = false

        settingsButton.bezelStyle = .inline
        settingsButton.isBordered = false
        if let gear = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "偏好设置") {
            settingsButton.image = gear
            settingsButton.imagePosition = .imageOnly
        } else {
            settingsButton.title = "⚙"
        }
        settingsButton.contentTintColor = .secondaryLabelColor
        settingsButton.target = self
        settingsButton.action = #selector(openSettingsClicked)
        settingsButton.toolTip = "偏好设置"
        settingsButton.translatesAutoresizingMaskIntoConstraints = false

        headerView.addSubview(sourcePopup)
        headerView.addSubview(arrowLabel)
        headerView.addSubview(targetPopup)
        headerView.addSubview(enginePopup)
        headerView.addSubview(spinner)
        headerView.addSubview(modeButton)
        headerView.addSubview(powerButton)
        headerView.addSubview(settingsButton)

        // Input scroll view
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView

        // Preview divider + container
        previewDivider.boxType = .separator
        previewDivider.translatesAutoresizingMaskIntoConstraints = false

        previewContainer.translatesAutoresizingMaskIntoConstraints = false

        accentBar.wantsLayer = true
        accentBar.layer?.cornerRadius = 1.5
        accentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        accentBar.translatesAutoresizingMaskIntoConstraints = false

        previewLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        previewLabel.textColor = .labelColor
        previewLabel.isSelectable = false
        previewLabel.maximumNumberOfLines = 6
        previewLabel.lineBreakMode = .byWordWrapping
        previewLabel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        metaLabel.textColor = .tertiaryLabelColor
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        fixKeyButton.bezelStyle = .rounded
        fixKeyButton.controlSize = .small
        fixKeyButton.target = self
        fixKeyButton.action = #selector(openSettingsClicked)
        fixKeyButton.isHidden = true
        fixKeyButton.translatesAutoresizingMaskIntoConstraints = false

        previewContainer.addSubview(accentBar)
        previewContainer.addSubview(previewLabel)
        previewContainer.addSubview(metaLabel)
        previewContainer.addSubview(fixKeyButton)

        // Footer bar
        footerDivider.boxType = .separator
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        let footerView = NSView()
        footerView.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        axWarningButton.bezelStyle = .inline
        axWarningButton.isBordered = false
        axWarningButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        axWarningButton.contentTintColor = .systemOrange
        axWarningButton.target = self
        axWarningButton.action = #selector(requestAccessibilityClicked)
        axWarningButton.toolTip = "点击授权辅助功能"
        axWarningButton.translatesAutoresizingMaskIntoConstraints = false

        footerView.addSubview(hintLabel)
        footerView.addSubview(axWarningButton)

        visualEffect.addSubview(headerView)
        visualEffect.addSubview(scrollView)
        visualEffect.addSubview(previewDivider)
        visualEffect.addSubview(previewContainer)
        visualEffect.addSubview(footerDivider)
        visualEffect.addSubview(footerView)

        scrollHeightConstraint = scrollView.heightAnchor.constraint(equalToConstant: 40)
        previewContainerHeightConstraint = previewContainer.heightAnchor.constraint(equalToConstant: 0)
        previewLabelTrailingConstraint = previewLabel.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -14)

        let accentBottomConstraint = accentBar.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -10)
        accentBottomConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: visualEffect.topAnchor, constant: 8),
            headerView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            headerView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),
            headerView.heightAnchor.constraint(equalToConstant: 24),

            sourcePopup.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            sourcePopup.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            sourcePopup.heightAnchor.constraint(equalToConstant: 21),

            arrowLabel.leadingAnchor.constraint(equalTo: sourcePopup.trailingAnchor, constant: 3),
            arrowLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            targetPopup.leadingAnchor.constraint(equalTo: arrowLabel.trailingAnchor, constant: 3),
            targetPopup.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            targetPopup.heightAnchor.constraint(equalToConstant: 21),

            enginePopup.leadingAnchor.constraint(equalTo: targetPopup.trailingAnchor, constant: 6),
            enginePopup.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            enginePopup.heightAnchor.constraint(equalToConstant: 21),

            spinner.leadingAnchor.constraint(equalTo: enginePopup.trailingAnchor, constant: 6),
            spinner.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            settingsButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            settingsButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 20),
            settingsButton.heightAnchor.constraint(equalToConstant: 20),

            powerButton.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -4),
            powerButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            powerButton.widthAnchor.constraint(equalToConstant: 20),
            powerButton.heightAnchor.constraint(equalToConstant: 20),

            modeButton.trailingAnchor.constraint(equalTo: powerButton.leadingAnchor, constant: -6),
            modeButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            modeButton.heightAnchor.constraint(equalToConstant: 20),

            scrollView.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            scrollView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),
            scrollHeightConstraint,

            previewDivider.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 4),
            previewDivider.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            previewDivider.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),

            previewContainer.topAnchor.constraint(equalTo: previewDivider.bottomAnchor),
            previewContainer.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            previewContainer.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            previewContainerHeightConstraint,

            accentBar.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 14),
            accentBar.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 10),
            accentBottomConstraint,
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            previewLabel.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 10),
            previewLabelTrailingConstraint,
            previewLabel.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 9),

            metaLabel.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -14),
            metaLabel.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -5),

            fixKeyButton.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -14),
            fixKeyButton.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),

            footerDivider.topAnchor.constraint(equalTo: previewContainer.bottomAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 12),
            footerDivider.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),

            footerView.topAnchor.constraint(equalTo: footerDivider.bottomAnchor),
            footerView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 14),
            footerView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -12),
            footerView.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor, constant: -4),
            footerView.heightAnchor.constraint(equalToConstant: 24),

            hintLabel.leadingAnchor.constraint(equalTo: footerView.leadingAnchor),
            hintLabel.centerYAnchor.constraint(equalTo: footerView.centerYAnchor),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: axWarningButton.leadingAnchor, constant: -8),

            axWarningButton.trailingAnchor.constraint(equalTo: footerView.trailingAnchor),
            axWarningButton.centerYAnchor.constraint(equalTo: footerView.centerYAnchor)
        ])
    }

    private func bindHandlers() {
        textView.onEscape = { [weak self] in
            self?.handleEscape()
        }

        textView.onTextEdited = { [weak self] newText, hasMarkedText in
            guard let self else { return }
            self.emptyDismissTask?.cancel()
            self.emptyDismissTask = nil

            if !newText.isEmpty || hasMarkedText {
                self.hasReceivedContentInSession = true
            }

            // Always cancel in-flight translation & keep stateMachine synced BEFORE scheduling empty auto-dismiss
            self.translationTask?.cancel()
            self.translationTask = nil
            self.requestGeneration &+= 1
            self.stateMachine.updateInputText(newText)

            // If user deleted everything in the staging bar (and IME is not composing), auto-hide cleanly!
            if newText.isEmpty && !hasMarkedText && self.hasReceivedContentInSession && self.panel.isVisible {
                self.emptyDismissTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled,
                          let self,
                          self.panel.isVisible,
                          self.textView.string.isEmpty,
                          !self.textView.hasMarkedText() else { return }
                    self.dismiss(restorePreviousApp: true)
                }
                return
            }

            self.renderState()
            self.resizeKeepingBottomAnchored()
        }

        textView.onConfirm = { [weak self] forceAutoSend in
            self?.handleConfirm(forceAutoSend: forceAutoSend)
        }
    }

    private func configureLanguagePopup(_ popup: NSPopUpButton, languages: [DeepLLanguage], action: Selector) {
        popup.controlSize = .small
        popup.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        popup.bezelStyle = .recessed
        popup.isBordered = true
        popup.removeAllItems()
        for lang in languages {
            popup.addItem(withTitle: lang.displayName)
        }
        popup.target = self
        popup.action = action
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
        popup.toolTip = "选择翻译引擎（快捷键 ⌘E 切换）"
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

    private func applyConfig(_ config: AppConfig) {
        textView.confirmKey = config.confirmKey
        textView.targetLanguageName = config.stagingTargetLanguage.displayName
        modeButton.title = config.deliveryMode.shortLabel
        if let sIdx = sourceLanguages.firstIndex(of: config.stagingSourceLanguage) {
            sourcePopup.selectItem(at: sIdx)
        }
        if let tIdx = targetLanguages.firstIndex(of: config.stagingTargetLanguage) {
            targetPopup.selectItem(at: tIdx)
        }
        if let eIdx = engines.firstIndex(of: config.activeEngine) {
            enginePopup.selectItem(at: eIdx)
        }
        renderState()
    }

    private func retranslateIfShowingResult() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, (stateMachine.previewOutput != nil || stateMachine.errorMessage != nil || stateMachine.isTranslating) {
            translationTask?.cancel()
            translationTask = nil
            requestGeneration &+= 1
            stateMachine.invalidatePreviewForRetranslate()
            handleConfirm(forceAutoSend: false)
        }
        panel.makeFirstResponder(textView)
    }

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
        let chosen = sourceLanguages[idx]
        ConfigStore.shared.update { $0.stagingSourceLanguage = chosen }
        retranslateIfShowingResult()
    }

    @objc private func targetLanguageChanged() {
        let idx = targetPopup.indexOfSelectedItem
        guard idx >= 0 && idx < targetLanguages.count else { return }
        let chosen = targetLanguages[idx]
        ConfigStore.shared.update { $0.stagingTargetLanguage = chosen }
        retranslateIfShowingResult()
    }

    // MARK: - Actions & State Machine Integration

    private func handleEscape() {
        _ = stateMachine.handleEscape()
        dismiss(restorePreviousApp: true)
    }

    private func handleConfirm(forceAutoSend: Bool) {
        if stateMachine.inputText != textView.string {
            stateMachine.updateInputText(textView.string)
        }

        let effect = stateMachine.handleConfirm(forceAutoSend: forceAutoSend)
        renderState()
        resizeKeepingBottomAnchored()

        switch effect {
        case .none:
            break

        case .dismiss:
            dismiss(restorePreviousApp: true)

        case .requestTranslation(let sourceText):
            translationTask?.cancel()
            requestGeneration &+= 1
            let gen = requestGeneration
            translationTask = Task { @MainActor [weak self] in
                do {
                    let output = try await TranslationService.shared.translate(sourceText)
                    guard !Task.isCancelled, let self, self.requestGeneration == gen else { return }
                    self.stateMachine.handleTranslationSuccess(output, for: sourceText)
                    self.renderState()
                    self.resizeKeepingBottomAnchored()
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, self.requestGeneration == gen else { return }
                    self.stateMachine.handleTranslationFailure(error.localizedDescription, for: sourceText)
                    self.renderState()
                    self.resizeKeepingBottomAnchored()
                }
            }

        case .commit(let translatedText, let overrideAutoSend):
            let cfg = ConfigStore.shared.config
            let shouldAutoSend = overrideAutoSend || (cfg.deliveryMode == .insertAndSend)
            let target = previousApp

            // Immediately hide staging bar so screen stays clean until the user starts typing again!
            isInjecting = true
            translationTask?.cancel()
            translationTask = nil
            requestGeneration &+= 1
            emptyDismissTask?.cancel()
            emptyDismissTask = nil
            textView.string = ""
            hasReceivedContentInSession = false
            needsInitialKeyReplay = false
            visualEffect.state = .inactive
            panel.orderOut(nil)
            onVisibilityChanged?(false)

            TextInjector.inject(
                text: translatedText,
                into: target,
                autoSend: shouldAutoSend,
                autoSendKey: cfg.autoSendKey
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.isInjecting = false
                    self?.onInjectionCompleted?()
                }
            }
        }
    }

    @objc private func engineChanged() {
        let idx = enginePopup.indexOfSelectedItem
        guard idx >= 0 && idx < engines.count else { return }
        let chosen = engines[idx]
        ConfigStore.shared.update { $0.activeEngine = chosen }
        retranslateIfShowingResult()
    }

    private func cycleEngine() {
        ConfigStore.shared.update { cfg in
            cfg.activeEngine = cfg.activeEngine.next
        }
        retranslateIfShowingResult()
    }

    @objc private func toggleDeliveryMode() {
        ConfigStore.shared.update { cfg in
            cfg.deliveryMode = (cfg.deliveryMode == .insertOnly) ? .insertAndSend : .insertOnly
        }
        panel.makeFirstResponder(textView)
    }

    @objc private func disableModeClicked() {
        onDisableTranslationMode?()
    }

    @objc private func openSettingsClicked() {
        isOpeningSettings = true
        dismiss(restorePreviousApp: false)
        isOpeningSettings = false
        onOpenSettings?()
    }

    @objc private func requestAccessibilityClicked() {
        AccessibilityPermission.requestPrompt()
        axWarningButton.isHidden = AccessibilityPermission.isTrusted
    }

    // MARK: - Rendering & Dynamic Sizing

    private func renderState() {
        let cfg = ConfigStore.shared.config
        let confirmLabel = cfg.confirmKey.shortLabel
        axWarningButton.isHidden = AccessibilityPermission.isTrusted

        switch stateMachine.phase {
        case .editing:
            spinner.stopAnimation(nil)
            previewDivider.isHidden = true
            previewContainer.isHidden = true
            fixKeyButton.isHidden = true
            previewLabelTrailingConstraint.constant = -14
            previewLabel.stringValue = ""
            metaLabel.stringValue = ""
            hintLabel.stringValue = "\(confirmLabel) 翻译 · ⌘1~6 切语种 · ⌘E 切引擎 · Esc 隐藏"

        case .translating:
            spinner.startAnimation(nil)
            previewDivider.isHidden = true
            previewContainer.isHidden = true
            fixKeyButton.isHidden = true
            previewLabelTrailingConstraint.constant = -14
            hintLabel.stringValue = "\(cfg.activeEngine.shortName) 翻译中... · 退格修改 · Esc 取消"

        case .preview(let output):
            spinner.stopAnimation(nil)
            previewDivider.isHidden = false
            previewContainer.isHidden = false
            fixKeyButton.isHidden = true
            previewLabelTrailingConstraint.constant = -14
            accentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            previewLabel.textColor = .labelColor
            previewLabel.stringValue = output.translatedText
            metaLabel.stringValue = output.fromCache ? "⚡ 缓存" : "\(output.latencyMs)ms"

            if cfg.deliveryMode == .insertAndSend {
                hintLabel.stringValue = "\(confirmLabel) 填入并发送 · 退格修改 · Esc 隐藏"
            } else {
                let quickSend = (cfg.confirmKey == .cmdEnter) ? "" : " · ⌘Enter 直接发"
                hintLabel.stringValue = "\(confirmLabel) 填入聊天栏\(quickSend) · 退格修改 · Esc 隐藏"
            }

        case .error(_, let message):
            spinner.stopAnimation(nil)
            previewDivider.isHidden = false
            previewContainer.isHidden = false
            accentBar.layer?.backgroundColor = NSColor.systemOrange.cgColor
            previewLabel.textColor = .systemOrange
            previewLabel.stringValue = message
            metaLabel.stringValue = ""
            let showFixButton = shouldShowFixKeyButton(message: message, config: cfg)
            fixKeyButton.isHidden = !showFixButton
            previewLabelTrailingConstraint.constant = showFixButton ? -108 : -14
            hintLabel.stringValue = "\(confirmLabel) 重试 · 退格修改 · Esc 隐藏"
        }
    }

    private func shouldShowFixKeyButton(message: String, config: AppConfig) -> Bool {
        if !config.hasAPIKey { return true }
        return message.contains("403") || message.contains("[108]") || message.contains("[110]") || message.contains("[202]") || message.contains("密钥") || message.contains("API Key")
    }

    private func computeInputHeight() -> CGFloat {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else {
            return 40
        }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc).height + textView.textContainerInset.height * 2 + 4
        return min(max(used, 40), 108)
    }

    private func computePreviewHeight() -> CGFloat {
        switch stateMachine.phase {
        case .editing, .translating:
            return 0
        case .preview(let output):
            let text = output.translatedText
            let availableWidth = panelWidth - 42
            let rect = (text as NSString).boundingRect(
                with: NSSize(width: availableWidth, height: 150),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium)]
            )
            return min(max(ceil(rect.height) + 30, 52), 160)
        case .error(_, let message):
            let showFixButton = shouldShowFixKeyButton(message: message, config: ConfigStore.shared.config)
            let availableWidth = panelWidth - (showFixButton ? 136 : 42)
            let rect = (message as NSString).boundingRect(
                with: NSSize(width: availableWidth, height: 80),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium)]
            )
            return max(ceil(rect.height) + 24, 48)
        }
    }

    private func computeDesiredHeight() -> CGFloat {
        let inputH = computeInputHeight()
        let previewH = computePreviewHeight()
        scrollHeightConstraint.constant = inputH
        previewContainerHeightConstraint.constant = previewH
        return 72 + inputH + previewH
    }

    /// Expands or shrinks panel height while keeping the bottom edge anchored right above the chat box.
    private func resizeKeepingBottomAnchored() {
        let newHeight = computeDesiredHeight()
        var frame = panel.frame
        let delta = newHeight - frame.height
        guard abs(delta) > 0.5 else { return }

        frame.size.height = newHeight
        if let screen = panel.screen ?? NSScreen.main {
            let maxTop = screen.visibleFrame.maxY - 12
            if frame.maxY > maxTop {
                frame.origin.y = max(screen.visibleFrame.minY + 12, maxTop - newHeight)
            }
        }
        panel.setFrame(frame, display: true, animate: false)
    }
}
