import Cocoa
import TransCore

/// Menu bar icon with live ON/OFF status badge and quick-control menu.
@MainActor
public final class StatusBarController: NSObject {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let openMainWindowItem = NSMenuItem(title: "打开翻译窗口", action: #selector(openMainWindowClicked), keyEquivalent: "")
    private let showStagingItem = NSMenuItem(title: "立即呼出暂存条", action: #selector(showStagingClicked), keyEquivalent: "")
    private let toggleModeItem = NSMenuItem(title: "翻译模式", action: #selector(toggleModeClicked), keyEquivalent: "")
    private let toggleSelectionItem = NSMenuItem(title: "划词翻译", action: #selector(toggleSelectionClicked), keyEquivalent: "")
    private let engineDeepLItem = NSMenuItem(title: "DeepL API", action: #selector(selectDeepLEngine), keyEquivalent: "")
    private let engineYoudaoItem = NSMenuItem(title: "有道智云翻译", action: #selector(selectYoudaoEngine), keyEquivalent: "")
    private let targetLanguageMenuItem = NSMenuItem(title: "暂存目标语言", action: nil, keyEquivalent: "")
    private let targetLanguageSubmenu = NSMenu(title: "暂存目标语言")
    private var targetLanguageItems: [DeepLLanguage: NSMenuItem] = [:]
    private let insertOnlyItem = NSMenuItem(title: "仅填入聊天栏（等我手动发）", action: #selector(selectInsertOnly), keyEquivalent: "")
    private let insertAndSendItem = NSMenuItem(title: "填入并自动发送", action: #selector(selectInsertAndSend), keyEquivalent: "")
    private let permissionItem = NSMenuItem(title: "辅助功能权限", action: #selector(permissionClicked), keyEquivalent: "")
    private let settingsItem = NSMenuItem(title: "偏好设置...", action: #selector(settingsClicked), keyEquivalent: ",")
    private let quitItem = NSMenuItem(title: "退出 ChatTrans", action: #selector(quitClicked), keyEquivalent: "q")

    private var configObserverID: UUID?

    public var onOpenMainWindow: (() -> Void)?
    public var onShowStagingNow: (() -> Void)?
    public var onToggleTranslationMode: (() -> Void)?
    public var onToggleSelectionTranslate: (() -> Void)?
    public var onOpenSettings: (() -> Void)?

    public func refreshPermissionStatus() {
        refreshUI(config: ConfigStore.shared.config)
    }

    public override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        setupMenu()
        refreshUI(config: ConfigStore.shared.config)

        configObserverID = ConfigStore.shared.addObserver { [weak self] cfg in
            Task { @MainActor [weak self] in
                self?.refreshUI(config: cfg)
            }
        }
    }

    deinit {
        if let id = configObserverID {
            ConfigStore.shared.removeObserver(id)
        }
    }

    private func setupMenu() {
        menu.delegate = self

        for item in [openMainWindowItem, showStagingItem, toggleModeItem, toggleSelectionItem, engineDeepLItem, engineYoudaoItem, insertOnlyItem, insertAndSendItem, permissionItem, settingsItem, quitItem] {
            item.target = self
        }

        menu.addItem(openMainWindowItem)
        menu.addItem(showStagingItem)
        menu.addItem(.separator())
        menu.addItem(toggleModeItem)
        menu.addItem(toggleSelectionItem)
        menu.addItem(.separator())

        let engineHeader = NSMenuItem(title: "翻译引擎", action: nil, keyEquivalent: "")
        engineHeader.isEnabled = false
        menu.addItem(engineHeader)
        menu.addItem(engineDeepLItem)
        menu.addItem(engineYoudaoItem)
        menu.addItem(.separator())

        targetLanguageSubmenu.removeAllItems()
        targetLanguageItems.removeAll()
        for lang in DeepLLanguage.targetLanguages {
            let item = NSMenuItem(title: "\(lang.displayName)（\(lang.shortName)）", action: #selector(selectTargetLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lang.rawValue
            targetLanguageSubmenu.addItem(item)
            targetLanguageItems[lang] = item
        }
        targetLanguageMenuItem.submenu = targetLanguageSubmenu
        menu.addItem(targetLanguageMenuItem)
        menu.addItem(.separator())

        let deliveryHeader = NSMenuItem(title: "确认上屏方式", action: nil, keyEquivalent: "")
        deliveryHeader.isEnabled = false
        menu.addItem(deliveryHeader)
        menu.addItem(insertOnlyItem)
        menu.addItem(insertAndSendItem)

        menu.addItem(.separator())
        menu.addItem(permissionItem)
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        // Left-click pops up the main translator window to the front; right-click (or Ctrl+click) opens the menu.
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp ||
            (event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            refreshUI(config: ConfigStore.shared.config)
            statusItem.menu = menu
            sender.performClick(nil)
        } else {
            onOpenMainWindow?()
        }
    }

    private func refreshUI(config: AppConfig) {
        let enabled = config.isTranslationModeEnabled
        let axTrusted = AccessibilityPermission.isTrusted

        if let button = statusItem.button {
            let symbolName = enabled ? "character.bubble.fill" : "character.bubble"
            if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ChatTrans") {
                symbol.isTemplate = true
                button.image = symbol
            }
            button.imagePosition = .imageLeading
            if enabled {
                button.title = axTrusted
                    ? " \(config.stagingTargetLanguage.shortName)"
                    : " \(config.stagingTargetLanguage.shortName) ⚠"
            } else {
                button.title = ""
            }
            button.alphaValue = enabled ? 1.0 : 0.6
            if enabled && !axTrusted {
                button.toolTip = "⚠️ 辅助功能权限未生效，打字暂存无法监听按键（右键菜单 → 开启/重新授权；重新编译后请先移除再勾选）\n左键打开翻译窗口（\(config.mainWindowHotkey.displayString)）· 右键打开菜单"
            } else {
                button.toolTip = enabled
                    ? "左键打开翻译窗口（\(config.mainWindowHotkey.displayString)）· 右键打开菜单\n打字暂存已开启（目标：\(config.stagingTargetLanguage.displayName)，\(config.triggerHotkey.displayString) 关闭）"
                    : "左键打开翻译窗口（\(config.mainWindowHotkey.displayString)）· 右键打开菜单\n打字暂存已关闭（\(config.triggerHotkey.displayString) 开启）"
            }
        }

        openMainWindowItem.title = "打开翻译窗口（\(config.mainWindowHotkey.displayString)）"

        toggleModeItem.title = enabled
            ? "打字暂存翻译：已开启（\(config.triggerHotkey.displayString) 关闭）"
            : "打字暂存翻译：已关闭（\(config.triggerHotkey.displayString) 开启）"
        toggleModeItem.state = enabled ? .on : .off

        let selTriggerDesc = config.enableEnterToTranslateSelection
            ? "Enter / \(config.selectionHotkey.displayString)"
            : config.selectionHotkey.displayString
        toggleSelectionItem.title = config.isSelectionTranslateEnabled
            ? "划词翻译：已开启（选中按 \(selTriggerDesc)）"
            : "划词翻译：已关闭"
        toggleSelectionItem.state = config.isSelectionTranslateEnabled ? .on : .off

        engineDeepLItem.state = (config.activeEngine == .deepl) ? .on : .off
        engineYoudaoItem.state = (config.activeEngine == .youdao) ? .on : .off

        targetLanguageMenuItem.title = "暂存目标语言：\(config.stagingTargetLanguage.displayName)"
        for (lang, item) in targetLanguageItems {
            item.state = (lang == config.stagingTargetLanguage) ? .on : .off
        }

        insertOnlyItem.state = (config.deliveryMode == .insertOnly) ? .on : .off
        insertAndSendItem.state = (config.deliveryMode == .insertAndSend) ? .on : .off

        if axTrusted {
            permissionItem.title = "辅助功能权限：已开启 ✓"
        } else {
            permissionItem.title = "⚠️ 开启/重新授权辅助功能权限..."
        }
    }

    @objc private func openMainWindowClicked() {
        onOpenMainWindow?()
    }

    @objc private func showStagingClicked() {
        onShowStagingNow?()
    }

    @objc private func toggleModeClicked() {
        onToggleTranslationMode?()
    }

    @objc private func toggleSelectionClicked() {
        onToggleSelectionTranslate?()
    }

    @objc private func selectDeepLEngine() {
        ConfigStore.shared.update { $0.activeEngine = .deepl }
    }

    @objc private func selectYoudaoEngine() {
        ConfigStore.shared.update { $0.activeEngine = .youdao }
    }

    @objc private func selectTargetLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let lang = DeepLLanguage(rawValue: raw) else { return }
        ConfigStore.shared.update { $0.stagingTargetLanguage = lang }
    }

    @objc private func selectInsertOnly() {
        ConfigStore.shared.update { $0.deliveryMode = .insertOnly }
    }

    @objc private func selectInsertAndSend() {
        ConfigStore.shared.update { $0.deliveryMode = .insertAndSend }
    }

    @objc private func permissionClicked() {
        if AccessibilityPermission.isTrusted {
            AccessibilityPermission.openAccessibilitySettings()
        } else {
            AccessibilityPermission.requestPrompt()
        }
    }

    @objc private func settingsClicked() {
        onOpenSettings?()
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }
}

extension StatusBarController: NSMenuDelegate {
    public func menuWillOpen(_ menu: NSMenu) {
        refreshUI(config: ConfigStore.shared.config)
    }

    public func menuDidClose(_ menu: NSMenu) {
        statusItem.menu = nil
    }
}
