import Cocoa
import TransCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var mainWindowController: MainTranslatorWindowController?
    private var stagingController: StagingPanelController?
    private var selectionPopupController: SelectionPopupController?
    private var settingsController: SettingsWindowController?
    private var focusMonitor: InputFocusMonitor?
    private var selectionTriggerMonitor: SelectionTriggerMonitor?
    private var typingTap: TypingInterceptTap?
    private var modeToast: ModeToastController?
    private var configObserverID: UUID?

    private var lastObservedTranslationMode: Bool = false
    private var lastObservedSelectionEnabled: Bool = false
    private var lastObservedSelectionEnter: Bool = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installStandardEditMenu()

        let toast = ModeToastController()
        self.modeToast = toast

        let staging = StagingPanelController()
        self.stagingController = staging

        let selectionPopup = SelectionPopupController()
        self.selectionPopupController = selectionPopup

        let tap = TypingInterceptTap()
        self.typingTap = tap

        let monitor = InputFocusMonitor()
        self.focusMonitor = monitor

        let selMonitor = SelectionTriggerMonitor()
        self.selectionTriggerMonitor = selMonitor

        let settings = SettingsWindowController(
            onTriggerHotkeyChanged: { [weak self] newHotkey in
                self?.registerTriggerHotkey(newHotkey) ?? false
            },
            onSelectionHotkeyChanged: { [weak self] newHotkey in
                self?.registerSelectionHotkey(newHotkey) ?? false
            },
            onMainWindowHotkeyChanged: { [weak self] newHotkey in
                self?.registerMainWindowHotkey(newHotkey) ?? false
            }
        )
        self.settingsController = settings

        let mainWindow = MainTranslatorWindowController()
        mainWindow.onToggleTranslationMode = { [weak self] in
            self?.toggleTranslationMode()
        }
        mainWindow.onToggleSelectionTranslate = { [weak self] in
            self?.toggleSelectionTranslate()
        }
        mainWindow.onOpenSettings = { [weak settings] in
            settings?.show()
        }
        self.mainWindowController = mainWindow

        // Quietly arm/disarm typing interception based on whether an external editable text box has focus
        monitor.onInputFocusChanged = { [weak self] info in
            guard let self else { return }
            let cfg = ConfigStore.shared.config
            guard cfg.isTranslationModeEnabled else {
                self.typingTap?.setArmed(false)
                return
            }

            if self.typingTap?.isRunning == false && AccessibilityPermission.isTrusted {
                _ = self.typingTap?.start()
            }

            let stagingVisible = self.stagingController?.isVisible == true
            let stagingInjecting = self.stagingController?.isInjecting == true
            let selectionVisible = self.selectionPopupController?.isVisible == true
            let settingsKey = self.settingsController?.isKeyWindow == true
            let mainKey = self.mainWindowController?.isKeyWindow == true
            let shouldArm = (info != nil) && !stagingVisible && !stagingInjecting && !selectionVisible && !settingsKey && !mainKey
            self.typingTap?.setArmed(shouldArm)
        }

        // First letter typed in a focused chat box -> pop up staging bar using cached anchor (zero Main Thread AX IPC!)
        tap.onTypingStarted = { [weak self] in
            guard let self else { return }
            let frontApp = NSWorkspace.shared.frontmostApplication
            let isOwnAppFrontmost = frontApp?.bundleIdentifier == Bundle.main.bundleIdentifier
            if isOwnAppFrontmost ||
               self.settingsController?.isKeyWindow == true ||
               self.mainWindowController?.isKeyWindow == true {
                // Disarm and replay swallowed keys cleanly into our own focused window instead of dropping them!
                self.typingTap?.setArmed(false)
                self.typingTap?.flushAndReplayBufferedKeys()
                return
            }
            guard ConfigStore.shared.config.isTranslationModeEnabled,
                  self.stagingController?.isInjecting != true else {
                self.typingTap?.cancelHandoff()
                return
            }

            let cachedInput = self.focusMonitor?.currentInput
            let cachedMatchesFront = (cachedInput != nil) && (cachedInput?.app.processIdentifier == frontApp?.processIdentifier)
            let targetApp = cachedMatchesFront ? cachedInput?.app : frontApp
            let anchor = (cachedMatchesFront ? cachedInput?.anchor : nil) ?? CaretLocator.Anchor(
                rect: NSRect(x: NSEvent.mouseLocation.x - 20, y: NSEvent.mouseLocation.y - 10, width: 40, height: 24),
                source: .mouseFallback
            )
            self.mainWindowController?.hideIfNotOnActiveSpace()
            self.selectionPopupController?.dismiss(restorePreviousApp: false)
            self.stagingController?.presentForTyping(targetApp: targetApp, anchor: anchor)
        }

        // Bare Enter pressed right after drag/double-click selecting read-only text -> translate selection!
        tap.onSelectionEnterTriggered = { [weak self] in
            self?.triggerSelectionTranslation()
        }

        // Tab / Escape in external apps -> trigger debounced focus re-check without a duplicate global key monitor
        tap.onFocusNavKeyPressed = { [weak self] in
            self?.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.055)
        }

        selMonitor.onSelectionEnterArmedChanged = { [weak self] armed in
            guard let self else { return }
            let cfg = ConfigStore.shared.config
            let allow = armed &&
                cfg.isSelectionTranslateEnabled &&
                cfg.enableEnterToTranslateSelection &&
                self.stagingController?.isVisible != true &&
                self.stagingController?.isInjecting != true &&
                self.selectionPopupController?.isVisible != true &&
                self.settingsController?.isKeyWindow != true &&
                self.mainWindowController?.isKeyWindow != true
            if allow && self.typingTap?.isRunning == false && AccessibilityPermission.isTrusted {
                _ = self.typingTap?.start()
            }
            self.typingTap?.setSelectionEnterArmed(allow)
        }

        // Replay buffered initial letter(s) into StagingTextView's native Chinese IME
        staging.onReadyForKeyReplay = { [weak tap] in
            tap?.flushAndReplayBufferedKeys()
        }
        staging.onCancelHandoff = { [weak tap] in
            tap?.cancelHandoff()
        }

        staging.onVisibilityChanged = { [weak self] isVisible in
            guard let self else { return }
            if isVisible {
                self.typingTap?.setArmed(false)
                self.typingTap?.setSelectionEnterArmed(false)
            } else if self.stagingController?.isInjecting != true {
                self.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.08)
            }
        }

        staging.onInjectionCompleted = { [weak self] in
            self?.focusMonitor?.evaluateNow()
        }

        staging.onOpenSettings = { [weak settings] in
            settings?.show()
        }
        staging.onDisableTranslationMode = { [weak self] in
            self?.setTranslationMode(enabled: false, showToast: true)
        }

        selectionPopup.onOpenSettings = { [weak settings] in
            settings?.show()
        }
        selectionPopup.onVisibilityChanged = { [weak self] isVisible in
            guard let self else { return }
            if isVisible {
                self.typingTap?.setArmed(false)
                self.typingTap?.setSelectionEnterArmed(false)
            } else {
                self.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.06)
            }
        }

        let statusBar = StatusBarController()
        statusBar.onOpenMainWindow = { [weak mainWindow] in
            mainWindow?.show()
        }
        statusBar.onToggleTranslationMode = { [weak self] in
            self?.toggleTranslationMode()
        }
        statusBar.onToggleSelectionTranslate = { [weak self] in
            self?.toggleSelectionTranslate()
        }
        statusBar.onOpenSettings = { [weak settings] in
            settings?.show()
        }
        self.statusBarController = statusBar

        let cfg = ConfigStore.shared.config
        lastObservedTranslationMode = cfg.isTranslationModeEnabled
        lastObservedSelectionEnabled = cfg.isSelectionTranslateEnabled
        lastObservedSelectionEnter = cfg.enableEnterToTranslateSelection

        configObserverID = ConfigStore.shared.addObserver { [weak self] updated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let changed = updated.isTranslationModeEnabled != self.lastObservedTranslationMode ||
                              updated.isSelectionTranslateEnabled != self.lastObservedSelectionEnabled ||
                              updated.enableEnterToTranslateSelection != self.lastObservedSelectionEnter
                if changed {
                    self.lastObservedTranslationMode = updated.isTranslationModeEnabled
                    self.lastObservedSelectionEnabled = updated.isSelectionTranslateEnabled
                    self.lastObservedSelectionEnter = updated.enableEnterToTranslateSelection
                    self.syncMonitorsWithConfig(updated)
                }
            }
        }

        // Register all three global hotkeys and persist any fallback so UI stays synced
        var activeTrigger = cfg.triggerHotkey
        if !registerTriggerHotkey(activeTrigger) {
            if HotkeySpec.defaultTrigger != cfg.selectionHotkey &&
               HotkeySpec.defaultTrigger != cfg.mainWindowHotkey &&
               registerTriggerHotkey(.defaultTrigger) {
                activeTrigger = .defaultTrigger
            }
        }
        var activeSelection = cfg.selectionHotkey
        if !registerSelectionHotkey(activeSelection) {
            if HotkeySpec.defaultSelectionHotkey != activeTrigger &&
               HotkeySpec.defaultSelectionHotkey != cfg.mainWindowHotkey &&
               registerSelectionHotkey(.defaultSelectionHotkey) {
                activeSelection = .defaultSelectionHotkey
            }
        }
        var activeMainWindow = cfg.mainWindowHotkey
        if !registerMainWindowHotkey(activeMainWindow) {
            if HotkeySpec.defaultMainWindowHotkey != activeTrigger &&
               HotkeySpec.defaultMainWindowHotkey != activeSelection &&
               registerMainWindowHotkey(.defaultMainWindowHotkey) {
                activeMainWindow = .defaultMainWindowHotkey
            }
        }
        if activeTrigger != cfg.triggerHotkey ||
           activeSelection != cfg.selectionHotkey ||
           activeMainWindow != cfg.mainWindowHotkey {
            ConfigStore.shared.update {
                $0.triggerHotkey = activeTrigger
                $0.selectionHotkey = activeSelection
                $0.mainWindowHotkey = activeMainWindow
            }
        }

        syncMonitorsWithConfig(cfg)

        // Show main translator window on launch so users immediately have a full manual translation window
        mainWindow.show()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindowController?.show()
        return true
    }

    @objc private func openPreferencesFromMenu() {
        settingsController?.show()
    }

    private func toggleTranslationMode() {
        let next = !ConfigStore.shared.config.isTranslationModeEnabled
        setTranslationMode(enabled: next, showToast: true)
    }

    private func setTranslationMode(enabled: Bool, showToast: Bool) {
        lastObservedTranslationMode = enabled
        ConfigStore.shared.update { $0.isTranslationModeEnabled = enabled }
        syncMonitorsWithConfig(ConfigStore.shared.config)
        if !enabled {
            stagingController?.dismiss(restorePreviousApp: true)
        }
        if showToast {
            modeToast?.show(enabled: enabled)
        }
    }

    private func toggleSelectionTranslate() {
        let next = !ConfigStore.shared.config.isSelectionTranslateEnabled
        lastObservedSelectionEnabled = next
        ConfigStore.shared.update { $0.isSelectionTranslateEnabled = next }
        syncMonitorsWithConfig(ConfigStore.shared.config)
        if !next {
            selectionPopupController?.dismiss(restorePreviousApp: false)
        }
    }

    private func syncMonitorsWithConfig(_ cfg: AppConfig) {
        let needsTypingTap = cfg.isTranslationModeEnabled ||
            (cfg.isSelectionTranslateEnabled && cfg.enableEnterToTranslateSelection)

        if needsTypingTap {
            _ = typingTap?.start()
        } else {
            typingTap?.stop()
        }

        if cfg.isTranslationModeEnabled {
            focusMonitor?.start()
        } else {
            focusMonitor?.stop()
            typingTap?.setArmed(false)
        }

        if cfg.isSelectionTranslateEnabled && cfg.enableEnterToTranslateSelection {
            selectionTriggerMonitor?.start()
        } else {
            selectionTriggerMonitor?.stop()
            typingTap?.setSelectionEnterArmed(false)
        }
    }

    private func triggerSelectionTranslation() {
        let cfg = ConfigStore.shared.config
        guard cfg.isSelectionTranslateEnabled else { return }

        selectionTriggerMonitor?.disarmNow()
        let sourceApp = NSWorkspace.shared.frontmostApplication
        let mouseLocation = NSEvent.mouseLocation

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let text = await SelectionReader.readSelectedText(), !text.isEmpty else {
                return
            }
            self.mainWindowController?.hideIfNotOnActiveSpace()
            self.selectionPopupController?.showAndTranslate(
                text: text,
                near: mouseLocation,
                sourceApp: sourceApp
            )
        }
    }

    @discardableResult
    private func registerTriggerHotkey(_ spec: HotkeySpec) -> Bool {
        HotkeyManager.shared.register(spec, for: .toggleTranslationMode) { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleTranslationMode()
            }
        }
    }

    @discardableResult
    private func registerSelectionHotkey(_ spec: HotkeySpec) -> Bool {
        HotkeyManager.shared.register(spec, for: .selectionTranslate) { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerSelectionTranslation()
            }
        }
    }

    @discardableResult
    private func registerMainWindowHotkey(_ spec: HotkeySpec) -> Bool {
        HotkeyManager.shared.register(spec, for: .mainWindow) { [weak self] in
            Task { @MainActor [weak self] in
                self?.mainWindowController?.show()
            }
        }
    }

    private func installStandardEditMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let prefItem = NSMenuItem(title: "偏好设置...", action: #selector(openPreferencesFromMenu), keyEquivalent: ",")
        prefItem.target = self
        appMenu.addItem(prefItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 ChatTrans", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }
}
