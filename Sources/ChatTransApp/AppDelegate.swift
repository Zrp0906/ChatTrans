import Carbon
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
    private var tapRecoveryTask: Task<Void, Never>?
    private var wakeObservers: [NSObjectProtocol] = []

    private var lastObservedTranslationMode: Bool = false
    private var lastObservedSelectionEnabled: Bool = false
    private var lastObservedSelectionEnter: Bool = false

    private var isOwnUIBlockingInterception: Bool {
        stagingController?.isVisible == true ||
        stagingController?.isInjecting == true ||
        selectionPopupController?.isKeyWindow == true ||
        settingsController?.isKeyWindow == true ||
        mainWindowController?.isKeyWindow == true
    }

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

        // Skip background AX IPC while our own staging panel or key windows are active
        monitor.shouldPauseEvaluation = { [weak self] in
            self?.isOwnUIBlockingInterception == true
        }

        // Reflect TCC Accessibility trust transitions in menu bar immediately and auto-recover tap on grant
        monitor.onAccessibilityTrustChanged = { [weak self] isTrusted in
            guard let self else { return }
            self.statusBarController?.refreshPermissionStatus()
            if isTrusted {
                self.syncMonitorsWithConfig(ConfigStore.shared.config)
            }
        }

        // Universally arm typing interception for external non-security apps (disarms only on own UI / password fields)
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

            let shouldArm = (info != nil) && !self.isOwnUIBlockingInterception
            if shouldArm {
                self.typingTap?.ensureEnabledIfRunning()
            }
            self.typingTap?.setArmed(shouldArm)
        }

        // First letter typed in ANY external app -> pop up staging bar right above the active caret or clicked box!
        tap.onTypingStarted = { [weak self] in
            guard let self else { return }
            let frontApp = NSWorkspace.shared.frontmostApplication
            let bundleID = frontApp?.bundleIdentifier ?? ""
            let isOwnAppFrontmost = bundleID == Bundle.main.bundleIdentifier
            let isSecurityContext = IsSecureEventInputEnabled() ||
                InputFocusMonitor.excludedSecurityBundleIDs.contains(bundleID)
            if isOwnAppFrontmost ||
               isSecurityContext ||
               self.settingsController?.isKeyWindow == true ||
               self.mainWindowController?.isKeyWindow == true ||
               self.selectionPopupController?.isKeyWindow == true {
                // Disarm and replay swallowed keys cleanly into our own/password window instead of dropping them!
                self.typingTap?.setArmed(false)
                self.typingTap?.flushAndReplayBufferedKeys()
                return
            }
            guard ConfigStore.shared.config.isTranslationModeEnabled,
                  self.stagingController?.isInjecting != true else {
                self.typingTap?.cancelHandoff()
                return
            }

            let anchor = self.focusMonitor?.resolveBestAnchor(for: frontApp) ?? CaretLocator.Anchor(
                rect: NSRect(x: NSEvent.mouseLocation.x - 20, y: NSEvent.mouseLocation.y - 12, width: 40, height: 24),
                source: .mouseFallback
            )
            self.mainWindowController?.hideIfNotOnActiveSpace()
            self.selectionPopupController?.dismissIfNotPinned(restorePreviousApp: false)
            self.stagingController?.presentForTyping(targetApp: frontApp, anchor: anchor)
        }

        // Bare Enter pressed right after drag/double-click selecting read-only text -> translate selection!
        tap.onSelectionEnterTriggered = { [weak self] in
            self?.triggerSelectionTranslation()
        }

        // Tab / Esc / Cmd+L/K/F -> lightweight background secure-field & caret refresh
        tap.onFocusNavKeyPressed = { [weak self] in
            self?.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.05)
        }

        // Auto-recover once after a short cooldown if macOS forcefully disabled the event tap
        tap.onTapStoppedUnexpectedly = { [weak self] in
            self?.scheduleTapRecovery()
        }

        selMonitor.onSelectionEnterArmedChanged = { [weak self] armed in
            guard let self else { return }
            let cfg = ConfigStore.shared.config
            let allow = armed &&
                cfg.isSelectionTranslateEnabled &&
                cfg.enableEnterToTranslateSelection &&
                !self.isOwnUIBlockingInterception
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
                self.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.06)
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
                self.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.05)
            }
        }
        selectionPopup.onKeyStatusChanged = { [weak self] isKey in
            guard let self else { return }
            if isKey {
                self.typingTap?.setArmed(false)
                self.typingTap?.setSelectionEnterArmed(false)
            } else {
                self.focusMonitor?.scheduleDebouncedEvaluation(delay: 0.05)
            }
        }

        let statusBar = StatusBarController()
        statusBar.onOpenMainWindow = { [weak mainWindow] in
            mainWindow?.show()
        }
        statusBar.onShowStagingNow = { [weak self] in
            self?.presentStagingManually()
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

        // Re-verify event tap state after sleep/wake/session switches without extra polling
        let wsCenter = NSWorkspace.shared.notificationCenter
        for wakeName in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ] {
            wakeObservers.append(wsCenter.addObserver(
                forName: wakeName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.statusBarController?.refreshPermissionStatus()
                    let cfg = ConfigStore.shared.config
                    let needsTap = cfg.isTranslationModeEnabled ||
                        (cfg.isSelectionTranslateEnabled && cfg.enableEnterToTranslateSelection)
                    if needsTap && AccessibilityPermission.isTrusted {
                        if self.typingTap?.isRunning == true {
                            self.typingTap?.ensureEnabledIfRunning()
                        } else {
                            _ = self.typingTap?.start()
                        }
                    }
                }
            })
        }

        syncMonitorsWithConfig(cfg)

        // Show main translator window on launch so users immediately have a full manual translation window
        mainWindow.show()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        tapRecoveryTask?.cancel()
        tapRecoveryTask = nil
        for obs in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        wakeObservers.removeAll()
        focusMonitor?.stop()
        selectionTriggerMonitor?.stop()
        typingTap?.stop()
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
        statusBarController?.refreshPermissionStatus()
    }

    private func scheduleTapRecovery() {
        tapRecoveryTask?.cancel()
        tapRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            let cfg = ConfigStore.shared.config
            let needsTap = cfg.isTranslationModeEnabled ||
                (cfg.isSelectionTranslateEnabled && cfg.enableEnterToTranslateSelection)
            guard needsTap, AccessibilityPermission.isTrusted else { return }
            if self.typingTap?.isRunning == false {
                if self.typingTap?.start() == true {
                    self.focusMonitor?.evaluateNow()
                }
            } else {
                self.typingTap?.ensureEnabledIfRunning()
            }
        }
    }

    /// Manual fallback to open the staging bar immediately over the active app even when an app exposes no AX input role.
    private func presentStagingManually() {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let myBundleID = Bundle.main.bundleIdentifier
        let targetApp: NSRunningApplication?
        if let frontApp, frontApp.bundleIdentifier != myBundleID {
            targetApp = frontApp
        } else {
            targetApp = focusMonitor?.currentInput?.app
        }
        let primaryHeight = CaretLocator.resolvePrimaryScreenHeight()
        let fallbackMouse = NSEvent.mouseLocation

        Task { @MainActor [weak self] in
            guard let self else { return }
            let anchor: CaretLocator.Anchor
            if let targetApp {
                anchor = await Task.detached(priority: .userInitiated) {
                    CaretLocator.locateActiveInput(frontmostApp: targetApp, primaryScreenHeight: primaryHeight)
                }.value
            } else {
                anchor = CaretLocator.Anchor(
                    rect: NSRect(x: fallbackMouse.x - 20, y: fallbackMouse.y - 10, width: 40, height: 24),
                    source: .mouseFallback
                )
            }
            self.mainWindowController?.hideIfNotOnActiveSpace()
            self.selectionPopupController?.dismissIfNotPinned(restorePreviousApp: false)
            self.stagingController?.presentForTyping(targetApp: targetApp, anchor: anchor, expectKeyReplay: false)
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
