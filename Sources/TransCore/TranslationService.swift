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

    public func translate(_ rawText: String, bypassCache: Bool = false) async throws -> TranslationOutput {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TranslationOutput(sourceText: "", translatedText: "", fromCache: true, latencyMs: 0)
        }

        let cfg = configStore.config
        if cfg.enablePhraseCache && !bypassCache {
            if let cached = await cache.get(trimmed) {
                return TranslationOutput(
                    sourceText: trimmed,
                    translatedText: cached,
                    fromCache: true,
                    latencyMs: 0
                )
            }
        }

        let result = try await client.translateZhToEn(
            text: trimmed,
            apiKey: cfg.trimmedAPIKey,
            forcePro: cfg.forceProEndpoint
        )

        if cfg.enablePhraseCache {
            await cache.set(result.translatedText, for: trimmed)
        }
        return result
    }

    /// Test a candidate API key directly from the Settings screen without polluting the cache.
    public func testConnection(apiKey: String, forcePro: Bool) async throws -> TranslationOutput {
        try await client.translateZhToEn(
            text: "你好，测试连接",
            apiKey: apiKey,
            forcePro: forcePro
        )
    }

    public func clearCache() async {
        await cache.clear()
    }
}
