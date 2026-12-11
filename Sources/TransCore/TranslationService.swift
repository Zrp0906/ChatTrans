import Foundation

/// Coordinates selectable translation engines (DeepL / Youdao) with lightweight in-memory phrase caching.
public final class TranslationService: @unchecked Sendable {
    public static let shared = TranslationService()

    private let deeplClient: DeepLClient
    private let youdaoClient: YoudaoClient
    private let cache: PhraseCache
    private let configStore: ConfigStore

    public init(
        configStore: ConfigStore = .shared,
        http: HTTPClient = URLSessionHTTPClient(),
        cache: PhraseCache = PhraseCache()
    ) {
        self.configStore = configStore
        self.deeplClient = DeepLClient(http: http)
        self.youdaoClient = YoudaoClient(http: http)
        self.cache = cache
    }

    /// Translate using the configured outgoing staging bar language pair (default ZH -> EN).
    public func translate(
        _ rawText: String,
        overrideEngine: TranslationEngine? = nil,
        bypassCache: Bool = false
    ) async throws -> TranslationOutput {
        let cfg = configStore.config
        return try await translate(
            rawText,
            source: cfg.stagingSourceLanguage,
            target: cfg.stagingTargetLanguage,
            overrideEngine: overrideEngine,
            bypassCache: bypassCache
        )
    }

    /// Automatically infer direction for highlighted/selected text (Foreign -> Chinese, Chinese -> English).
    public func translateSelection(
        _ rawText: String,
        overrideEngine: TranslationEngine? = nil,
        bypassCache: Bool = false
    ) async throws -> TranslationOutput {
        let direction = DeepLClient.inferDirection(for: rawText)
        return try await translate(
            rawText,
            source: direction.sourceLanguage,
            target: direction.targetLanguage,
            overrideEngine: overrideEngine,
            bypassCache: bypassCache
        )
    }

    /// Translate using explicit source & target languages and the active (or overridden) engine.
    public func translate(
        _ rawText: String,
        source: DeepLLanguage,
        target: DeepLLanguage,
        overrideEngine: TranslationEngine? = nil,
        bypassCache: Bool = false
    ) async throws -> TranslationOutput {
        let cfg = configStore.config
        let engine = overrideEngine ?? cfg.activeEngine
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TranslationOutput(
                sourceText: "",
                translatedText: "",
                sourceLanguage: source,
                targetLanguage: target,
                engine: engine,
                fromCache: true,
                latencyMs: 0
            )
        }

        if source != .auto && source == target {
            return TranslationOutput(
                sourceText: trimmed,
                translatedText: trimmed,
                detectedSourceLanguage: source.deeplSourceCode,
                sourceLanguage: source,
                targetLanguage: target,
                engine: engine,
                fromCache: true,
                latencyMs: 0
            )
        }

        let cacheKey = "\(engine.rawValue)|\(source.rawValue)->\(target.rawValue)|\(trimmed)"
        if cfg.enablePhraseCache && !bypassCache {
            if let cached = await cache.getEntry(cacheKey) {
                return TranslationOutput(
                    sourceText: trimmed,
                    translatedText: cached.translatedText,
                    detectedSourceLanguage: cached.detectedSourceLanguage ?? source.deeplSourceCode,
                    sourceLanguage: source,
                    targetLanguage: target,
                    engine: engine,
                    dictionaryDetails: cached.dictionaryDetails,
                    fromCache: true,
                    latencyMs: 0
                )
            }
        }

        let result: TranslationOutput
        switch engine {
        case .deepl:
            result = try await deeplClient.translate(
                text: trimmed,
                source: source,
                target: target,
                apiKey: cfg.trimmedAPIKey,
                forcePro: cfg.forceProEndpoint
            )
        case .youdao:
            result = try await youdaoClient.translate(
                text: trimmed,
                source: source,
                target: target,
                appKey: cfg.trimmedYoudaoAppKey,
                appSecret: cfg.trimmedYoudaoAppSecret
            )
        }

        if cfg.enablePhraseCache {
            await cache.setEntry(
                CachedTranslation(
                    translatedText: result.translatedText,
                    detectedSourceLanguage: result.detectedSourceLanguage,
                    dictionaryDetails: result.dictionaryDetails
                ),
                for: cacheKey
            )
        }
        return result
    }

    /// Test a candidate DeepL API key directly from Settings.
    public func testConnection(apiKey: String, forcePro: Bool) async throws -> TranslationOutput {
        try await deeplClient.translate(
            text: "你好，测试连接",
            source: .zhHans,
            target: .en,
            apiKey: apiKey,
            forcePro: forcePro
        )
    }

    /// Test candidate Youdao AppKey + AppSecret directly from Settings.
    public func testYoudaoConnection(appKey: String, appSecret: String) async throws -> TranslationOutput {
        try await youdaoClient.translate(
            text: "你好，测试连接",
            source: .zhHans,
            target: .en,
            appKey: appKey,
            appSecret: appSecret
        )
    }

    public func clearCache() async {
        await cache.clear()
    }
}
