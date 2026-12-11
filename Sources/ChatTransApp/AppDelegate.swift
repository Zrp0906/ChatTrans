import Cocoa
import TransCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var stagingController: StagingPanelController?
    private var settingsController: SettingsWindowController?
    private var focusMonitor: InputFocusMonitor?
    private var typingTap: TypingInterceptTap?
    private var modeToast: ModeToastController?
    private var configObserverID: UUID?
    private var lastObservedModeEnabled: Bool = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installStandardEditMenu()

        let toast = ModeToastController()
        self.modeToast = toast

        let staging = StagingPanelController()
        self.stagingController = staging

        let tap = TypingInterceptTap()
        self.typingTap = tap

        let monitor = InputFocusMonitor()
        self.focusMonitor = monitor

        let settings = SettingsWindowController { [weak self] newHotkey in
            self?.registerTriggerHotkey(newHotkey) ?? false
        }
        self.settingsController = settings

        // Quietly arm/disarm typing interception based on whether an external editable text box has focus
        monitor.onInputFocusChanged = { [weak self] info in
            guard let self else { return }
            let enabled = ConfigStore.shared.config.isTranslationModeEnabled
            guard enabled else {
                self.typingTap?.setArmed(false)
                return
            }

            // Lazily start CGEventTap as soon as Accessibility permission is available
            if self.typingTap?.isRunning == false && AccessibilityPermission.isTrusted {
                _ = self.typingTap?.start()
            }

            let stagingVisible = self.stagingController?.isVisible == true
            let settingsKey = self.settingsController?.isKeyWindow == true
            let shouldArm = (info != nil) && !stagingVisible && !settingsKey
            self.typingTap?.setArmed(shouldArm)
        }

        // First letter typed in a focused chat box -> pop up staging bar right above the caret/input box!
        tap.onTypingStarted = { [weak self] in
            guard let self else { return }
            guard ConfigStore.shared.config.isTranslationModeEnabled,
                  self.settingsController?.isKeyWindow != true else {
                self.typingTap?.cancelHandoff()
                return
            }

            let targetApp = self.focusMonitor?.currentInput?.app ?? NSWorkspace.shared.frontmostApplication
            let anchor = CaretLocator.locateActiveInput(frontmostApp: targetApp)
            self.stagingController?.presentForTyping(targetApp: targetApp, anchor: anchor)
        }

        // Once StagingTextView is key & ready, replay buffered initial letter(s) into the user's Chinese IME
        staging.onReadyForKeyReplay = { [weak tap] in
            tap?.flushAndReplayBufferedKeys()
        }

        // Re-evaluate tap arming whenever staging bar opens or hides
        staging.onVisibilityChanged = { [weak self] isVisible in
            guard let self else { return }
            if isVisible {
                self.typingTap?.setArmed(false)
            } else {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    self?.focusMonitor?.evaluateNow()
                }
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

        let statusBar = StatusBarController()
        statusBar.onToggleTranslationMode = { [weak self] in
            self?.toggleTranslationMode()
        }
        statusBar.onOpenSettings = { [weak settings] in
            settings?.show()
        }
        self.statusBarController = statusBar

        let cfg = ConfigStore.shared.config
        lastObservedModeEnabled = cfg.isTranslationModeEnabled

        configObserverID = ConfigStore.shared.addObserver { [weak self] updated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if updated.isTranslationModeEnabled != self.lastObservedModeEnabled {
                    self.lastObservedModeEnabled = updated.isTranslationModeEnabled
                    self.applyTranslationModeState(enabled: updated.isTranslationModeEnabled, showToast: false)
                }
            }
        }

        if !registerTriggerHotkey(cfg.triggerHotkey) {
            _ = registerTriggerHotkey(.defaultTrigger)
        }

        applyTranslationModeState(enabled: cfg.isTranslationModeEnabled, showToast: false)

        if !cfg.hasAPIKey {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                settings.show()
            }
        }
    }

    private func toggleTranslationMode() {
        let next = !ConfigStore.shared.config.isTranslationModeEnabled
        setTranslationMode(enabled: next, showToast: true)
    }

    private func setTranslationMode(enabled: Bool, showToast: Bool) {
        lastObservedModeEnabled = enabled
        ConfigStore.shared.update { $0.isTranslationModeEnabled = enabled }
        applyTranslationModeState(enabled: enabled, showToast: showToast)
    }

    private func applyTranslationModeState(enabled: Bool, showToast: Bool) {
        if enabled {
            _ = typingTap?.start()
            focusMonitor?.start()
            if showToast {
                modeToast?.show(enabled: true)
            }
        } else {
            typingTap?.stop()
            focusMonitor?.stop()
            stagingController?.dismiss(restorePreviousApp: true)
            if showToast {
                modeToast?.show(enabled: false)
            }
        }
    }

    @discardableResult
    private func registerTriggerHotkey(_ spec: HotkeySpec) -> Bool {
        HotkeyManager.shared.register(spec) { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleTranslationMode()
            }
        }
    }

    private func installStandardEditMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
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
