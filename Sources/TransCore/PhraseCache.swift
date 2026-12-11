import Foundation

/// Full cached translation payload preserving detected language and optional dictionary details.
public struct CachedTranslation: Equatable, Sendable {
    public let translatedText: String
    public let detectedSourceLanguage: String?
    public let dictionaryDetails: String?

    public init(
        translatedText: String,
        detectedSourceLanguage: String? = nil,
        dictionaryDetails: String? = nil
    ) {
        self.translatedText = translatedText
        self.detectedSourceLanguage = detectedSourceLanguage
        self.dictionaryDetails = dictionaryDetails
    }
}

/// Lightweight bounded in-memory LRU + TTL cache for repeated chat phrases.
public actor PhraseCache {
    private struct Entry {
        let value: CachedTranslation
        let expiresAt: Date
        var lastAccess: Date
    }

    private let maxEntries: Int
    private let ttlSeconds: TimeInterval
    private var storage: [String: Entry] = [:]

    public init(maxEntries: Int = 200, ttlSeconds: TimeInterval = 3600) {
        self.maxEntries = maxEntries
        self.ttlSeconds = ttlSeconds
    }

    public func getEntry(_ key: String, now: Date = Date()) -> CachedTranslation? {
        guard var entry = storage[key] else { return nil }
        if entry.expiresAt <= now {
            storage.removeValue(forKey: key)
            return nil
        }
        entry.lastAccess = now
        storage[key] = entry
        return entry.value
    }

    public func setEntry(_ value: CachedTranslation, for key: String, now: Date = Date()) {
        storage[key] = Entry(
            value: value,
            expiresAt: now.addingTimeInterval(ttlSeconds),
            lastAccess: now
        )
        if storage.count > maxEntries {
            pruneExpired(now: now)
        }
        if storage.count > maxEntries {
            evictOldest()
        }
    }

    /// Backwards-compatible convenience getter returning only the translated text string.
    public func get(_ sourceText: String, now: Date = Date()) -> String? {
        getEntry(sourceText, now: now)?.translatedText
    }

    /// Backwards-compatible convenience setter storing a plain translated text string.
    public func set(_ translatedText: String, for sourceText: String, now: Date = Date()) {
        setEntry(CachedTranslation(translatedText: translatedText), for: sourceText, now: now)
    }

    public func clear() {
        storage.removeAll(keepingCapacity: false)
    }

    public var count: Int {
        storage.count
    }

    private func pruneExpired(now: Date) {
        storage = storage.filter { $0.value.expiresAt > now }
    }

    private func evictOldest() {
        let overflow = storage.count - maxEntries
        guard overflow > 0 else { return }
        let oldestKeys = storage
            .sorted { $0.value.lastAccess < $1.value.lastAccess }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            storage.removeValue(forKey: key)
        }
    }
}
