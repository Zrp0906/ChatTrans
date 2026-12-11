import Darwin
import Foundation

/// Selectable translation engine backend.
public enum TranslationEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case deepl = "deepl"
    case youdao = "youdao"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deepl: return "DeepL API"
        case .youdao: return "有道智云翻译"
        }
    }

    public var shortName: String {
        switch self {
        case .deepl: return "DeepL"
        case .youdao: return "有道"
        }
    }

    public var next: TranslationEngine {
        switch self {
        case .deepl: return .youdao
        case .youdao: return .deepl
        }
    }
}

/// Key used for the 2-step flow: Step 1 translates, Step 2 inserts into the chat input box.
public enum ConfirmKey: String, CaseIterable, Codable, Identifiable, Sendable {
    case enter = "enter"
    case tab = "tab"
    case space = "space"
    case cmdEnter = "cmd_enter"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .enter: return "Enter（推荐）"
        case .tab: return "Tab"
        case .space: return "Space（空格）"
        case .cmdEnter: return "⌘ + Enter"
        }
    }

    public var shortLabel: String {
        switch self {
        case .enter: return "Enter"
        case .tab: return "Tab"
        case .space: return "Space"
        case .cmdEnter: return "⌘Enter"
        }
    }

    public var editingSecondaryHint: String {
        switch self {
        case .enter: return "⇧Enter 换行"
        case .tab: return "Enter 换行"
        case .space: return "⇧Space 输入空格"
        case .cmdEnter: return "Enter 换行"
        }
    }
}

/// What happens after inserting the English translation into the chat box.
public enum DeliveryMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case insertOnly = "insert_only"
    case insertAndSend = "insert_and_send"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .insertOnly: return "填入聊天栏（等我手动发送）"
        case .insertAndSend: return "填入并自动发送"
        }
    }

    public var shortLabel: String {
        switch self {
        case .insertOnly: return "手动发"
        case .insertAndSend: return "自动发"
        }
    }
}

/// Which key triggers message sending in the target chat app when `autoSend` is active.
public enum AutoSendKey: String, CaseIterable, Codable, Identifiable, Sendable {
    case enter = "enter"
    case cmdEnter = "cmd_enter"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .enter: return "Enter"
        case .cmdEnter: return "⌘ + Enter"
        }
    }
}

/// Carbon global hotkey descriptor (stored as virtual keyCode + modifier bitmask).
public struct HotkeySpec: Codable, Equatable, Sendable {
    /// macOS virtual key code (default 49 = Space).
    public var keyCode: UInt32
    /// Custom modifier bitmask matching our portable flags (bit 0: cmd, bit 1: shift, bit 2: option, bit 3: control).
    public var modifiers: UInt32

    public static let cmdMask: UInt32 = 1 << 0
    public static let shiftMask: UInt32 = 1 << 1
    public static let optionMask: UInt32 = 1 << 2
    public static let controlMask: UInt32 = 1 << 3

    /// Default global trigger: Option + Space (⌥Space).
    public static let defaultTrigger = HotkeySpec(keyCode: 49, modifiers: optionMask)
    /// Default selection-translate hotkey: Option + D (⌥D).
    public static let defaultSelectionHotkey = HotkeySpec(keyCode: 2, modifiers: optionMask)
    /// Default main translator window hotkey: Option + T (⌥T).
    public static let defaultMainWindowHotkey = HotkeySpec(keyCode: 17, modifiers: optionMask)

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var displayString: String {
        var parts = ""
        if (modifiers & Self.controlMask) != 0 { parts += "⌃" }
        if (modifiers & Self.optionMask) != 0 { parts += "⌥" }
        if (modifiers & Self.shiftMask) != 0 { parts += "⇧" }
        if (modifiers & Self.cmdMask) != 0 { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    public static func keyName(for keyCode: UInt32) -> String {
        switch keyCode {
        case 49: return "Space"
        case 36: return "Return"
        case 48: return "Tab"
        case 53: return "Esc"
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 25: return "9"
        case 26: return "7"
        case 28: return "8"
        case 29: return "0"
        case 31: return "O"
        case 32: return "U"
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 40: return "K"
        case 45: return "N"
        case 46: return "M"
        case 50: return "`"
        default: return "Key(\(keyCode))"
        }
    }
}

/// Application configuration persisted locally at ~/Library/Application Support/ChatTrans/config.json (0600).
public struct AppConfig: Codable, Equatable, Sendable {
    public var activeEngine: TranslationEngine
    public var deeplAPIKey: String
    /// Optional override: if false, `:fx` keys auto-use Free API and non-`:fx` keys use Pro API.
    public var forceProEndpoint: Bool
    public var youdaoAppKey: String
    public var youdaoAppSecret: String
    public var triggerHotkey: HotkeySpec
    public var confirmKey: ConfirmKey
    public var deliveryMode: DeliveryMode
    public var autoSendKey: AutoSendKey
    public var enablePhraseCache: Bool
    /// Master toggle: when ON, staging bar automatically pops up when typing; when OFF, normal IME only.
    public var isTranslationModeEnabled: Bool
    /// Independent toggle for highlight/selection translation.
    public var isSelectionTranslateEnabled: Bool
    /// Global shortcut to translate currently selected text anywhere (default: ⌥D).
    public var selectionHotkey: HotkeySpec
    /// Global shortcut to summon the main translator window to the front (default: ⌥T).
    public var mainWindowHotkey: HotkeySpec
    /// When true, pressing Enter right after drag/double-click selecting read-only text translates it immediately.
    public var enableEnterToTranslateSelection: Bool
    /// Source language for the outgoing chat staging bar (default: Simplified Chinese).
    public var stagingSourceLanguage: DeepLLanguage
    /// Target language for the outgoing chat staging bar (default: English).
    public var stagingTargetLanguage: DeepLLanguage

    public init(
        activeEngine: TranslationEngine = .deepl,
        deeplAPIKey: String = "",
        forceProEndpoint: Bool = false,
        youdaoAppKey: String = "",
        youdaoAppSecret: String = "",
        triggerHotkey: HotkeySpec = .defaultTrigger,
        confirmKey: ConfirmKey = .enter,
        deliveryMode: DeliveryMode = .insertOnly,
        autoSendKey: AutoSendKey = .enter,
        enablePhraseCache: Bool = true,
        isTranslationModeEnabled: Bool = true,
        isSelectionTranslateEnabled: Bool = true,
        selectionHotkey: HotkeySpec = .defaultSelectionHotkey,
        mainWindowHotkey: HotkeySpec = .defaultMainWindowHotkey,
        enableEnterToTranslateSelection: Bool = true,
        stagingSourceLanguage: DeepLLanguage = .zhHans,
        stagingTargetLanguage: DeepLLanguage = .en
    ) {
        self.activeEngine = activeEngine
        self.deeplAPIKey = deeplAPIKey
        self.forceProEndpoint = forceProEndpoint
        self.youdaoAppKey = youdaoAppKey
        self.youdaoAppSecret = youdaoAppSecret
        self.triggerHotkey = triggerHotkey
        self.confirmKey = confirmKey
        self.deliveryMode = deliveryMode
        self.autoSendKey = autoSendKey
        self.enablePhraseCache = enablePhraseCache
        self.isTranslationModeEnabled = isTranslationModeEnabled
        self.isSelectionTranslateEnabled = isSelectionTranslateEnabled
        self.selectionHotkey = selectionHotkey
        self.mainWindowHotkey = mainWindowHotkey
        self.enableEnterToTranslateSelection = enableEnterToTranslateSelection
        self.stagingSourceLanguage = stagingSourceLanguage
        self.stagingTargetLanguage = stagingTargetLanguage
    }

    // Backwards-compatible decoding for existing V1 config.json files
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.activeEngine = try c.decodeIfPresent(TranslationEngine.self, forKey: .activeEngine) ?? .deepl
        self.deeplAPIKey = try c.decodeIfPresent(String.self, forKey: .deeplAPIKey) ?? ""
        self.forceProEndpoint = try c.decodeIfPresent(Bool.self, forKey: .forceProEndpoint) ?? false
        self.youdaoAppKey = try c.decodeIfPresent(String.self, forKey: .youdaoAppKey) ?? ""
        self.youdaoAppSecret = try c.decodeIfPresent(String.self, forKey: .youdaoAppSecret) ?? ""
        self.triggerHotkey = try c.decodeIfPresent(HotkeySpec.self, forKey: .triggerHotkey) ?? .defaultTrigger
        self.confirmKey = try c.decodeIfPresent(ConfirmKey.self, forKey: .confirmKey) ?? .enter
        self.deliveryMode = try c.decodeIfPresent(DeliveryMode.self, forKey: .deliveryMode) ?? .insertOnly
        self.autoSendKey = try c.decodeIfPresent(AutoSendKey.self, forKey: .autoSendKey) ?? .enter
        self.enablePhraseCache = try c.decodeIfPresent(Bool.self, forKey: .enablePhraseCache) ?? true
        self.isTranslationModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .isTranslationModeEnabled) ?? true
        self.isSelectionTranslateEnabled = try c.decodeIfPresent(Bool.self, forKey: .isSelectionTranslateEnabled) ?? true
        self.selectionHotkey = try c.decodeIfPresent(HotkeySpec.self, forKey: .selectionHotkey) ?? .defaultSelectionHotkey
        self.mainWindowHotkey = try c.decodeIfPresent(HotkeySpec.self, forKey: .mainWindowHotkey) ?? .defaultMainWindowHotkey
        self.enableEnterToTranslateSelection = try c.decodeIfPresent(Bool.self, forKey: .enableEnterToTranslateSelection) ?? true
        self.stagingSourceLanguage = try c.decodeIfPresent(DeepLLanguage.self, forKey: .stagingSourceLanguage) ?? .zhHans
        self.stagingTargetLanguage = try c.decodeIfPresent(DeepLLanguage.self, forKey: .stagingTargetLanguage) ?? .en
    }

    public var trimmedAPIKey: String {
        deeplAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedYoudaoAppKey: String {
        youdaoAppKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedYoudaoAppSecret: String {
        youdaoAppSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func isEngineConfigured(_ engine: TranslationEngine) -> Bool {
        switch engine {
        case .deepl:
            return !trimmedAPIKey.isEmpty
        case .youdao:
            return !trimmedYoudaoAppKey.isEmpty && !trimmedYoudaoAppSecret.isEmpty
        }
    }

    public var hasAPIKey: Bool {
        isEngineConfigured(activeEngine)
    }
}

/// Thread-safe JSON config store with owner-only file permissions (0600).
public final class ConfigStore: @unchecked Sendable {
    public static let shared = ConfigStore()

    private let lock = NSLock()
    private let ioLock = NSLock()
    private let fileURL: URL
    private var _config: AppConfig
    private var observers: [UUID: (AppConfig) -> Void] = [:]

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.fileURL = appSupport
                .appendingPathComponent("ChatTrans", isDirectory: true)
                .appendingPathComponent("config.json")
        }
        self._config = Self.load(from: self.fileURL) ?? AppConfig()
    }

    public var config: AppConfig {
        lock.lock()
        defer { lock.unlock() }
        return _config
    }

    public func update(_ mutate: (inout AppConfig) -> Void) {
        lock.lock()
        var next = _config
        mutate(&next)
        guard next != _config else {
            lock.unlock()
            return
        }
        _config = next
        let snapshotObservers = Array(observers.values)
        lock.unlock()

        saveLatest()
        let latest = config
        for obs in snapshotObservers {
            obs(latest)
        }
    }

    @discardableResult
    public func addObserver(_ handler: @escaping (AppConfig) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    private static func load(from url: URL) -> AppConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AppConfig.self, from: data)
    }

    /// Serialized, atomic write creating the temp file directly with 0600 permissions before writing secrets.
    private func saveLatest() {
        ioLock.lock()
        defer { ioLock.unlock() }

        let latest = config
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(latest) else { return }

        let tmpURL = dir.appendingPathComponent(".config-\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o600))
        guard fd >= 0 else { return }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 {
                    writeOK = false
                    break
                }
                offset += written
                remaining -= written
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        _ = Darwin.close(fd)

        if writeOK {
            if Darwin.rename(tmpURL.path, fileURL.path) != 0 {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        } else {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }
}
