import Foundation

/// Coordinates DeepL API translation with lightweight in-memory phrase caching.
public final class TranslationService: @unchecked Sendable {
    public static let shared = TranslationService()

    private let client: DeepLClient
    private let cache: PhraseCache
    private let configStore: ConfigStore

    public init(
        configStore: ConfigStore = .shared,
        http: HTTPClient = URLSessionHTTPClient(),
        cache: PhraseCache = PhraseCache()
    ) {
        self.configStore = configStore
        self.client = DeepLClient(http: http)
        self.cache = cache
    }

    /// Translate Chinese -> English (used by the outgoing staging bar).
    public func translate(_ rawText: String, bypassCache: Bool = false) async throws -> TranslationOutput {
        try await translate(rawText, source: .zhHans, target: .en, bypassCache: bypassCache)
    }

    /// Automatically infer direction for highlighted/selected text (Foreign -> Chinese, Chinese -> English).
    public func translateSelection(_ rawText: String, bypassCache: Bool = false) async throws -> TranslationOutput {
        let direction = DeepLClient.inferDirection(for: rawText)
        return try await translate(
            rawText,
            source: direction.sourceLanguage,
            target: direction.targetLanguage,
            bypassCache: bypassCache
        )
    }

    /// Translate using explicit source & target languages (used by selectable popup dropdowns).
    public func translate(
        _ rawText: String,
        source: DeepLLanguage,
        target: DeepLLanguage,
        bypassCache: Bool = false
    ) async throws -> TranslationOutput {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TranslationOutput(
                sourceText: "",
                translatedText: "",
                sourceLanguage: source,
                targetLanguage: target,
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
                fromCache: true,
                latencyMs: 0
            )
        }

        let cfg = configStore.config
        let cacheKey = "\(source.rawValue)->\(target.rawValue)|\(trimmed)"
        if cfg.enablePhraseCache && !bypassCache {
            if let cached = await cache.get(cacheKey) {
                return TranslationOutput(
                    sourceText: trimmed,
                    translatedText: cached,
                    detectedSourceLanguage: source.deeplSourceCode,
                    sourceLanguage: source,
                    targetLanguage: target,
                    fromCache: true,
                    latencyMs: 0
                )
            }
        }

        let result = try await client.translate(
            text: trimmed,
            source: source,
            target: target,
            apiKey: cfg.trimmedAPIKey,
            forcePro: cfg.forceProEndpoint
        )

        if cfg.enablePhraseCache {
            await cache.set(result.translatedText, for: cacheKey)
        }
        return result
    }

    /// Test a candidate API key directly from the Settings screen without polluting the cache.
    public func testConnection(apiKey: String, forcePro: Bool) async throws -> TranslationOutput {
        try await client.translate(
            text: "你好，测试连接",
            source: .zhHans,
            target: .en,
            apiKey: apiKey,
            forcePro: forcePro
        )
    }

    public func clearCache() async {
        await cache.clear()
    }
}
