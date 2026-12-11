import Carbon
import Cocoa
import SwiftUI
import TransCore

/// Minimal, clean V1 Preferences Window (DeepL API Key + Hotkey Recorder + Confirm Key + Delivery Mode + Accessibility).
@MainActor
public final class SettingsWindowController: NSObject {
    private var window: NSWindow?
    private let viewModel: SettingsViewModel

    public init(onHotkeyChanged: @escaping (HotkeySpec) -> Bool) {
        self.viewModel = SettingsViewModel(onHotkeyChanged: onHotkeyChanged)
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
            win.setContentSize(NSSize(width: 500, height: 550))
            win.center()
            win.isReleasedWhenClosed = false
            self.window = win
        }

        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var deeplAPIKey: String = ""
    @Published var forceProEndpoint: Bool = false
    @Published var triggerHotkey: HotkeySpec = .defaultTrigger
    @Published var confirmKey: ConfirmKey = .enter
    @Published var deliveryMode: DeliveryMode = .insertOnly
    @Published var autoSendKey: AutoSendKey = .enter
    @Published var enablePhraseCache: Bool = true
    @Published var isTranslationModeEnabled: Bool = true

    @Published var showAPIKey: Bool = false
    @Published var isTestingConnection: Bool = false
    @Published var testStatusMessage: String = ""
    @Published var testStatusIsSuccess: Bool = false

    @Published var isRecordingHotkey: Bool = false
    @Published var hotkeyError: String = ""
    @Published var isAccessibilityTrusted: Bool = false
    @Published var cacheClearedNotice: Bool = false

    private let onHotkeyChanged: (HotkeySpec) -> Bool
    private var keyMonitor: Any?
    private var axTimer: Timer?

    init(onHotkeyChanged: @escaping (HotkeySpec) -> Bool) {
        self.onHotkeyChanged = onHotkeyChanged
        reloadFromStore()
        startAccessibilityPolling()
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        axTimer?.invalidate()
    }

    func reloadFromStore() {
        let cfg = ConfigStore.shared.config
        deeplAPIKey = cfg.deeplAPIKey
        forceProEndpoint = cfg.forceProEndpoint
        triggerHotkey = cfg.triggerHotkey
        confirmKey = cfg.confirmKey
        deliveryMode = cfg.deliveryMode
        autoSendKey = cfg.autoSendKey
        enablePhraseCache = cfg.enablePhraseCache
        isTranslationModeEnabled = cfg.isTranslationModeEnabled
        isAccessibilityTrusted = AccessibilityPermission.isTrusted
    }

    func saveChanges() {
        ConfigStore.shared.update { cfg in
            cfg.deeplAPIKey = deeplAPIKey
            cfg.forceProEndpoint = forceProEndpoint
            cfg.triggerHotkey = triggerHotkey
            cfg.confirmKey = confirmKey
            cfg.deliveryMode = deliveryMode
            cfg.autoSendKey = autoSendKey
            cfg.enablePhraseCache = enablePhraseCache
            cfg.isTranslationModeEnabled = isTranslationModeEnabled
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
                testStatusMessage = "连接成功：\"\(result.translatedText)\"（\(result.latencyMs)ms）"
            } catch {
                isTestingConnection = false
                testStatusIsSuccess = false
                testStatusMessage = error.localizedDescription
            }
        }
    }

    func toggleHotkeyRecording() {
        if isRecordingHotkey {
            stopHotkeyRecording()
        } else {
            startHotkeyRecording()
        }
    }

    func resetDefaultHotkey() {
        stopHotkeyRecording()
        applyHotkey(.defaultTrigger)
    }

    private func startHotkeyRecording() {
        isRecordingHotkey = true
        hotkeyError = ""
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopHotkeyRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            // Require at least one modifier key (Cmd / Option / Control) for a global trigger hotkey
            guard !flags.intersection([.command, .option, .control]).isEmpty else {
                self.hotkeyError = "全局热键至少需要包含 ⌘ / ⌥ / ⌃ 之一"
                return nil
            }

            var mask: UInt32 = 0
            if flags.contains(.command) { mask |= HotkeySpec.cmdMask }
            if flags.contains(.shift) { mask |= HotkeySpec.shiftMask }
            if flags.contains(.option) { mask |= HotkeySpec.optionMask }
            if flags.contains(.control) { mask |= HotkeySpec.controlMask }

            let spec = HotkeySpec(keyCode: UInt32(event.keyCode), modifiers: mask)
            self.stopHotkeyRecording()
            self.applyHotkey(spec)
            return nil
        }
    }

    private func stopHotkeyRecording() {
        isRecordingHotkey = false
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func applyHotkey(_ spec: HotkeySpec) {
        let ok = onHotkeyChanged(spec)
        if ok {
            triggerHotkey = spec
            hotkeyError = ""
            saveChanges()
        } else {
            hotkeyError = "热键 \(spec.displayString) 可能已被其他应用占用，请换一个组合"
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
        isAccessibilityTrusted = AccessibilityPermission.isTrusted
    }

    private func startAccessibilityPolling() {
        axTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.isAccessibilityTrusted = AccessibilityPermission.isTrusted
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        Form {
            Section {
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

                HStack(spacing: 10) {
                    Button {
                        vm.testConnection()
                    } label: {
                        if vm.isTestingConnection {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试连接")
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
                Label("DeepL 翻译引擎（中文 → 英文）", systemImage: "globe")
            }

            Section {
                Toggle("开启翻译模式（开始打字时弹出，不打字自动隐藏）", isOn: $vm.isTranslationModeEnabled)
                    .onChange(of: vm.isTranslationModeEnabled) { _, _ in vm.saveChanges() }

                HStack {
                    Text("翻译模式开关热键")
                    Spacer()
                    Button {
                        vm.toggleHotkeyRecording()
                    } label: {
                        Text(vm.isRecordingHotkey ? "请按下组合键... (Esc取消)" : vm.triggerHotkey.displayString)
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(vm.isRecordingHotkey ? .orange : .accentColor)

                    if vm.triggerHotkey != .defaultTrigger {
                        Button("恢复默认") {
                            vm.resetDefaultHotkey()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                if !vm.hotkeyError.isEmpty {
                    Text(vm.hotkeyError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Picker("两步确认键", selection: $vm.confirmKey) {
                    ForEach(ConfirmKey.allCases) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .onChange(of: vm.confirmKey) { _, _ in vm.saveChanges() }

                Text("开启后平时完全隐藏；在聊天输入框开始打字时自动弹出暂存区，第 1 次按 \(vm.confirmKey.shortLabel) 翻译，第 2 次按 \(vm.confirmKey.shortLabel) 填入聊天栏并隐藏；删空或按 Esc 也会自动隐藏；按 \(vm.triggerHotkey.displayString) 随时关闭恢复正常输入法。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("开关与快捷键", systemImage: "keyboard")
            }

            Section {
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

                HStack {
                    Toggle("本地短语缓存（高频短句 0ms 出译文并省额度）", isOn: $vm.enablePhraseCache)
                        .onChange(of: vm.enablePhraseCache) { _, _ in vm.saveChanges() }
                    Spacer()
                    Button(vm.cacheClearedNotice ? "已清空 ✓" : "清空缓存") {
                        vm.clearCache()
                    }
                    .controlSize(.small)
                }
            } header: {
                Label("上屏与发送", systemImage: "paperplane")
            }

            Section {
                HStack {
                    Image(systemName: vm.isAccessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(vm.isAccessibilityTrusted ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.isAccessibilityTrusted ? "辅助功能权限已开启" : "尚未开启辅助功能权限")
                            .fontWeight(.medium)
                        Text("用于定位聊天输入框位置，以及将译文自动填入聊天栏。")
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
                Label("系统权限", systemImage: "lock.shield")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
        .frame(width: 500, height: 550)
    }
}
