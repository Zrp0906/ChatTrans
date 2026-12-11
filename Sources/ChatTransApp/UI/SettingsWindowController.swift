import Carbon
import Cocoa
import SwiftUI
import TransCore

/// Minimal, clean Preferences Window (DeepL Key + Typing Staging Bar + Selection Translate + Accessibility).
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel: SettingsViewModel

    public init(
        onTriggerHotkeyChanged: @escaping (HotkeySpec) -> Bool,
        onSelectionHotkeyChanged: @escaping (HotkeySpec) -> Bool
    ) {
        self.viewModel = SettingsViewModel(
            onTriggerHotkeyChanged: onTriggerHotkeyChanged,
            onSelectionHotkeyChanged: onSelectionHotkeyChanged
        )
        super.init()
    }

    public var isKeyWindow: Bool {
        window?.isKeyWindow == true
    }

    public func show() {
        viewModel.reloadFromStore()
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(vm: viewModel))
            let win = NSWindow(contentViewController: hosting)
            win.title = "ChatTrans 偏好设置"
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.setContentSize(NSSize(width: 520, height: 640))
            win.center()
            win.isReleasedWhenClosed = false
            win.delegate = self
            self.window = win
        }

        viewModel.beginAccessibilityPollingIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        viewModel.refreshAccessibilityStatus()
        viewModel.beginAccessibilityPollingIfNeeded()
    }

    public func windowWillClose(_ notification: Notification) {
        viewModel.stopAccessibilityPolling()
    }
}

@MainActor
final class SettingsViewModel: ObservableObject {
    enum RecordingTarget {
        case triggerMode
        case selectionTranslate
    }

    @Published var activeEngine: TranslationEngine = .deepl
    @Published var deeplAPIKey: String = ""
    @Published var forceProEndpoint: Bool = false
    @Published var youdaoAppKey: String = ""
    @Published var youdaoAppSecret: String = ""
    @Published var triggerHotkey: HotkeySpec = .defaultTrigger
    @Published var confirmKey: ConfirmKey = .enter
    @Published var deliveryMode: DeliveryMode = .insertOnly
    @Published var autoSendKey: AutoSendKey = .enter
    @Published var enablePhraseCache: Bool = true
    @Published var isTranslationModeEnabled: Bool = true
    @Published var stagingSourceLanguage: DeepLLanguage = .zhHans
    @Published var stagingTargetLanguage: DeepLLanguage = .en

    @Published var isSelectionTranslateEnabled: Bool = true
    @Published var selectionHotkey: HotkeySpec = .defaultSelectionHotkey
    @Published var enableEnterToTranslateSelection: Bool = true

    @Published var showAPIKey: Bool = false
    @Published var showYoudaoSecret: Bool = false
    @Published var isTestingConnection: Bool = false
    @Published var testStatusMessage: String = ""
    @Published var testStatusIsSuccess: Bool = false

    @Published var recordingTarget: RecordingTarget?
    @Published var hotkeyError: String = ""
    @Published var isAccessibilityTrusted: Bool = false
    @Published var cacheClearedNotice: Bool = false

    private let onTriggerHotkeyChanged: (HotkeySpec) -> Bool
    private let onSelectionHotkeyChanged: (HotkeySpec) -> Bool
    private var keyMonitor: Any?
    private var axTimer: Timer?
    private var configObserverID: UUID?
    private var isReloadingFromStore = false

    init(
        onTriggerHotkeyChanged: @escaping (HotkeySpec) -> Bool,
        onSelectionHotkeyChanged: @escaping (HotkeySpec) -> Bool
    ) {
        self.onTriggerHotkeyChanged = onTriggerHotkeyChanged
        self.onSelectionHotkeyChanged = onSelectionHotkeyChanged
        reloadFromStore()
        // Keep Settings live-synced whenever external UI (menu bar / ⌘E / ⌘2 / ⌥Space) updates ConfigStore
        configObserverID = ConfigStore.shared.addObserver { [weak self] cfg in
            Task { @MainActor [weak self] in
                self?.applyExternalConfig(cfg)
            }
        }
    }

    deinit {
        if let id = configObserverID {
            ConfigStore.shared.removeObserver(id)
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        axTimer?.invalidate()
    }

    func reloadFromStore() {
        applyExternalConfig(ConfigStore.shared.config)
        isAccessibilityTrusted = AccessibilityPermission.isTrusted
    }

    private func applyExternalConfig(_ cfg: AppConfig) {
        isReloadingFromStore = true
        defer { isReloadingFromStore = false }
        if activeEngine != cfg.activeEngine { activeEngine = cfg.activeEngine }
        if deeplAPIKey != cfg.deeplAPIKey { deeplAPIKey = cfg.deeplAPIKey }
        if forceProEndpoint != cfg.forceProEndpoint { forceProEndpoint = cfg.forceProEndpoint }
        if youdaoAppKey != cfg.youdaoAppKey { youdaoAppKey = cfg.youdaoAppKey }
        if youdaoAppSecret != cfg.youdaoAppSecret { youdaoAppSecret = cfg.youdaoAppSecret }
        if triggerHotkey != cfg.triggerHotkey { triggerHotkey = cfg.triggerHotkey }
        if confirmKey != cfg.confirmKey { confirmKey = cfg.confirmKey }
        if deliveryMode != cfg.deliveryMode { deliveryMode = cfg.deliveryMode }
        if autoSendKey != cfg.autoSendKey { autoSendKey = cfg.autoSendKey }
        if enablePhraseCache != cfg.enablePhraseCache { enablePhraseCache = cfg.enablePhraseCache }
        if isTranslationModeEnabled != cfg.isTranslationModeEnabled { isTranslationModeEnabled = cfg.isTranslationModeEnabled }
        if stagingSourceLanguage != cfg.stagingSourceLanguage { stagingSourceLanguage = cfg.stagingSourceLanguage }
        if stagingTargetLanguage != cfg.stagingTargetLanguage { stagingTargetLanguage = cfg.stagingTargetLanguage }
        if isSelectionTranslateEnabled != cfg.isSelectionTranslateEnabled { isSelectionTranslateEnabled = cfg.isSelectionTranslateEnabled }
        if selectionHotkey != cfg.selectionHotkey { selectionHotkey = cfg.selectionHotkey }
        if enableEnterToTranslateSelection != cfg.enableEnterToTranslateSelection { enableEnterToTranslateSelection = cfg.enableEnterToTranslateSelection }
    }

    func saveChanges() {
        guard !isReloadingFromStore else { return }
        ConfigStore.shared.update { cfg in
            cfg.activeEngine = activeEngine
            cfg.deeplAPIKey = deeplAPIKey
            cfg.forceProEndpoint = forceProEndpoint
            cfg.youdaoAppKey = youdaoAppKey
            cfg.youdaoAppSecret = youdaoAppSecret
            cfg.triggerHotkey = triggerHotkey
            cfg.confirmKey = confirmKey
            cfg.deliveryMode = deliveryMode
            cfg.autoSendKey = autoSendKey
            cfg.enablePhraseCache = enablePhraseCache
            cfg.isTranslationModeEnabled = isTranslationModeEnabled
            cfg.stagingSourceLanguage = stagingSourceLanguage
            cfg.stagingTargetLanguage = stagingTargetLanguage
            cfg.isSelectionTranslateEnabled = isSelectionTranslateEnabled
            cfg.selectionHotkey = selectionHotkey
            cfg.enableEnterToTranslateSelection = enableEnterToTranslateSelection
        }
    }

    var endpointHint: String {
        let trimmed = deeplAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "以 :fx 结尾的 Key 自动走 Free 端点，其余走 Pro 端点"
        }
        let url = DeepLClient.endpoint(forAPIKey: trimmed, forcePro: forceProEndpoint)
        return url == DeepLClient.freeEndpoint
            ? "当前端点：DeepL Free (api-free.deepl.com)"
            : "当前端点：DeepL Pro (api.deepl.com)"
    }

    func testConnection() {
        saveChanges()
        switch activeEngine {
        case .deepl:
            let key = deeplAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                testStatusIsSuccess = false
                testStatusMessage = "请先输入 DeepL API Key"
                return
            }
            isTestingConnection = true
            testStatusMessage = "正在连接 DeepL..."
            testStatusIsSuccess = false
            Task {
                do {
                    let result = try await TranslationService.shared.testConnection(
                        apiKey: key,
                        forcePro: forceProEndpoint
                    )
                    isTestingConnection = false
                    testStatusIsSuccess = true
                    testStatusMessage = "DeepL 连接成功：\"\(result.translatedText)\"（\(result.latencyMs)ms）"
                } catch {
                    isTestingConnection = false
                    testStatusIsSuccess = false
                    testStatusMessage = error.localizedDescription
                }
            }

        case .youdao:
            let appKey = youdaoAppKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = youdaoAppSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !appKey.isEmpty && !secret.isEmpty else {
                testStatusIsSuccess = false
                testStatusMessage = "请先输入有道应用 ID 和应用密钥"
                return
            }
            isTestingConnection = true
            testStatusMessage = "正在连接有道智云..."
            testStatusIsSuccess = false
            Task {
                do {
                    let result = try await TranslationService.shared.testYoudaoConnection(
                        appKey: appKey,
                        appSecret: secret
                    )
                    isTestingConnection = false
                    testStatusIsSuccess = true
                    testStatusMessage = "有道连接成功：\"\(result.translatedText)\"（\(result.latencyMs)ms）"
                } catch {
                    isTestingConnection = false
                    testStatusIsSuccess = false
                    testStatusMessage = error.localizedDescription
                }
            }
        }
    }

    func toggleRecording(_ target: RecordingTarget) {
        if recordingTarget == target {
            stopHotkeyRecording()
        } else {
            startHotkeyRecording(for: target)
        }
    }

    func resetDefaultTriggerHotkey() {
        stopHotkeyRecording()
        applyHotkey(.defaultTrigger, for: .triggerMode)
    }

    func resetDefaultSelectionHotkey() {
        stopHotkeyRecording()
        applyHotkey(.defaultSelectionHotkey, for: .selectionTranslate)
    }

    private func startHotkeyRecording(for target: RecordingTarget) {
        stopHotkeyRecording()
        recordingTarget = target
        hotkeyError = ""
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activeTarget = self.recordingTarget else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopHotkeyRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard !flags.intersection([.command, .option, .control]).isEmpty else {
                self.hotkeyError = "全局快捷键至少需要包含 ⌘ / ⌥ / ⌃ 之一"
                return nil
            }

            var mask: UInt32 = 0
            if flags.contains(.command) { mask |= HotkeySpec.cmdMask }
            if flags.contains(.shift) { mask |= HotkeySpec.shiftMask }
            if flags.contains(.option) { mask |= HotkeySpec.optionMask }
            if flags.contains(.control) { mask |= HotkeySpec.controlMask }

            let spec = HotkeySpec(keyCode: UInt32(event.keyCode), modifiers: mask)
            self.stopHotkeyRecording()
            self.applyHotkey(spec, for: activeTarget)
            return nil
        }
    }

    private func stopHotkeyRecording() {
        recordingTarget = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func applyHotkey(_ spec: HotkeySpec, for target: RecordingTarget) {
        switch target {
        case .triggerMode:
            if spec == selectionHotkey {
                hotkeyError = "不能与划词翻译快捷键重复"
                return
            }
            if onTriggerHotkeyChanged(spec) {
                triggerHotkey = spec
                hotkeyError = ""
                saveChanges()
            } else {
                hotkeyError = "热键 \(spec.displayString) 可能已被其他应用占用，请换一个组合"
            }

        case .selectionTranslate:
            if spec == triggerHotkey {
                hotkeyError = "不能与翻译模式开关热键重复"
                return
            }
            if onSelectionHotkeyChanged(spec) {
                selectionHotkey = spec
                hotkeyError = ""
                saveChanges()
            } else {
                hotkeyError = "热键 \(spec.displayString) 可能已被其他应用占用，请换一个组合"
            }
        }
    }

    func clearCache() {
        Task {
            await TranslationService.shared.clearCache()
            cacheClearedNotice = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            cacheClearedNotice = false
        }
    }

    func requestAccessibility() {
        AccessibilityPermission.requestPrompt()
        refreshAccessibilityStatus()
        beginAccessibilityPollingIfNeeded()
    }

    func refreshAccessibilityStatus() {
        let trusted = AccessibilityPermission.isTrusted
        isAccessibilityTrusted = trusted
        if trusted {
            stopAccessibilityPolling()
        }
    }

    /// Only polls AX trust while the Settings window is open AND permission has not yet been granted (zero idle timers!).
    func beginAccessibilityPollingIfNeeded() {
        refreshAccessibilityStatus()
        guard !isAccessibilityTrusted, axTimer == nil else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAccessibilityStatus()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        axTimer = timer
    }

    func stopAccessibilityPolling() {
        axTimer?.invalidate()
        axTimer = nil
    }
}

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        Form {
            Section {
                Picker("当前默认引擎", selection: $vm.activeEngine) {
                    ForEach(TranslationEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: vm.activeEngine) { _, _ in
                    vm.testStatusMessage = ""
                    vm.saveChanges()
                }

                if vm.activeEngine == .deepl {
                    HStack(spacing: 8) {
                        Group {
                            if vm.showAPIKey {
                                TextField("输入 DeepL API Key（例如 xxxxxxxx-xxxx...:fx）", text: $vm.deeplAPIKey)
                            } else {
                                SecureField("输入 DeepL API Key（例如 xxxxxxxx-xxxx...:fx）", text: $vm.deeplAPIKey)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: vm.deeplAPIKey) { _, _ in vm.saveChanges() }

                        Button {
                            vm.showAPIKey.toggle()
                        } label: {
                            Image(systemName: vm.showAPIKey ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(vm.showAPIKey ? "隐藏 Key" : "显示 Key")
                    }

                    Toggle("强制使用 DeepL Pro 端点", isOn: $vm.forceProEndpoint)
                        .onChange(of: vm.forceProEndpoint) { _, _ in vm.saveChanges() }

                    Text(vm.endpointHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField("输入有道智云应用 ID（AppKey）", text: $vm.youdaoAppKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: vm.youdaoAppKey) { _, _ in vm.saveChanges() }

                    HStack(spacing: 8) {
                        Group {
                            if vm.showYoudaoSecret {
                                TextField("输入有道智云应用密钥（AppSecret）", text: $vm.youdaoAppSecret)
                            } else {
                                SecureField("输入有道智云应用密钥（AppSecret）", text: $vm.youdaoAppSecret)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: vm.youdaoAppSecret) { _, _ in vm.saveChanges() }

                        Button {
                            vm.showYoudaoSecret.toggle()
                        } label: {
                            Image(systemName: vm.showYoudaoSecret ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(vm.showYoudaoSecret ? "隐藏密钥" : "显示密钥")
                    }

                    Text("在有道智云控制台（ai.youdao.com）创建应用并绑定「文本翻译」服务即可获取。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Button {
                        vm.testConnection()
                    } label: {
                        if vm.isTestingConnection {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试 \(vm.activeEngine.shortName) 连接")
                        }
                    }
                    .disabled(vm.isTestingConnection)

                    if !vm.testStatusMessage.isEmpty {
                        Text(vm.testStatusMessage)
                            .font(.caption)
                            .foregroundStyle(vm.testStatusIsSuccess ? .green : .orange)
                            .lineLimit(2)
                    }
                }
            } header: {
                Label("翻译引擎（支持随时切换）", systemImage: "globe")
            }

            Section {
                Toggle("开启打字暂存翻译（开始打字时弹出，不打字自动隐藏）", isOn: $vm.isTranslationModeEnabled)
                    .onChange(of: vm.isTranslationModeEnabled) { _, _ in vm.saveChanges() }

                HStack {
                    Text("开关热键")
                    Spacer()
                    Button {
                        vm.toggleRecording(.triggerMode)
                    } label: {
                        Text(vm.recordingTarget == .triggerMode ? "请按下组合键... (Esc取消)" : vm.triggerHotkey.displayString)
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(vm.recordingTarget == .triggerMode ? .orange : .accentColor)

                    if vm.triggerHotkey != .defaultTrigger {
                        Button("恢复默认") {
                            vm.resetDefaultTriggerHotkey()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                Picker("暂存区源语言", selection: $vm.stagingSourceLanguage) {
                    ForEach(DeepLLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .onChange(of: vm.stagingSourceLanguage) { _, _ in vm.saveChanges() }

                Picker("暂存区目标语言", selection: $vm.stagingTargetLanguage) {
                    ForEach(DeepLLanguage.targetLanguages) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .onChange(of: vm.stagingTargetLanguage) { _, _ in vm.saveChanges() }

                Picker("两步确认键", selection: $vm.confirmKey) {
                    ForEach(ConfirmKey.allCases) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .onChange(of: vm.confirmKey) { _, _ in vm.saveChanges() }

                Picker("确认上屏后", selection: $vm.deliveryMode) {
                    ForEach(DeliveryMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .onChange(of: vm.deliveryMode) { _, _ in vm.saveChanges() }

                if vm.deliveryMode == .insertAndSend {
                    Picker("聊天软件发送键", selection: $vm.autoSendKey) {
                        ForEach(AutoSendKey.allCases) { k in
                            Text(k.displayName).tag(k)
                        }
                    }
                    .onChange(of: vm.autoSendKey) { _, _ in vm.saveChanges() }
                }
            } header: {
                Label("发消息 · 打字暂存区", systemImage: "keyboard")
            }

            Section {
                Toggle("开启划词翻译（外语 → 中文，中文 → 英文）", isOn: $vm.isSelectionTranslateEnabled)
                    .onChange(of: vm.isSelectionTranslateEnabled) { _, _ in vm.saveChanges() }

                HStack {
                    Text("划词翻译快捷键")
                    Spacer()
                    Button {
                        vm.toggleRecording(.selectionTranslate)
                    } label: {
                        Text(vm.recordingTarget == .selectionTranslate ? "请按下组合键... (Esc取消)" : vm.selectionHotkey.displayString)
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(vm.recordingTarget == .selectionTranslate ? .orange : .accentColor)

                    if vm.selectionHotkey != .defaultSelectionHotkey {
                        Button("恢复默认") {
                            vm.resetDefaultSelectionHotkey()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                Toggle("划选只读文字后按 Enter 直接翻译", isOn: $vm.enableEnterToTranslateSelection)
                    .disabled(!vm.isSelectionTranslateEnabled)
                    .onChange(of: vm.enableEnterToTranslateSelection) { _, _ in vm.saveChanges() }

                Text("在微信聊天记录、网页、PDF 等非输入框划选文字后直接按 Enter 即可弹出译文；任意位置（含输入框内）随时可按 \(vm.selectionHotkey.displayString) 翻译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !vm.hotkeyError.isEmpty {
                    Text(vm.hotkeyError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Label("看消息 · 划词翻译", systemImage: "text.magnifyingglass")
            }

            Section {
                HStack {
                    Toggle("本地短语缓存（高频短句 0ms 出译文并省额度）", isOn: $vm.enablePhraseCache)
                        .onChange(of: vm.enablePhraseCache) { _, _ in vm.saveChanges() }
                    Spacer()
                    Button(vm.cacheClearedNotice ? "已清空 ✓" : "清空缓存") {
                        vm.clearCache()
                    }
                    .controlSize(.small)
                }

                HStack {
                    Image(systemName: vm.isAccessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(vm.isAccessibilityTrusted ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.isAccessibilityTrusted ? "辅助功能权限已开启" : "尚未开启辅助功能权限")
                            .fontWeight(.medium)
                        Text("用于定位输入框、填入译文以及读取划词选区。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !vm.isAccessibilityTrusted {
                        Button("前往授权") {
                            vm.requestAccessibility()
                        }
                    } else {
                        Button("系统设置") {
                            AccessibilityPermission.openAccessibilitySettings()
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Label("缓存与权限", systemImage: "lock.shield")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
        .frame(width: 520, height: 640)
    }
}
