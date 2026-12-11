import Foundation

/// Lightweight in-memory LRU + TTL cache for repeated Chinese -> English chat phrases.
public actor PhraseCache {
    private struct Entry {
        let translatedText: String
        let expiresAt: Date
        var lastAccess: Date
    }

    private let maxEntries: Int
    private let ttlSeconds: TimeInterval
    private var storage: [String: Entry] = [:]

    public init(maxEntries: Int = 300, ttlSeconds: TimeInterval = 3600) {
        self.maxEntries = maxEntries
        self.ttlSeconds = ttlSeconds
    }

    public func get(_ sourceText: String, now: Date = Date()) -> String? {
        guard var entry = storage[sourceText] else { return nil }
        if entry.expiresAt <= now {
            storage.removeValue(forKey: sourceText)
            return nil
        }
        entry.lastAccess = now
        storage[sourceText] = entry
        return entry.translatedText
    }

    public func set(_ translatedText: String, for sourceText: String, now: Date = Date()) {
        storage[sourceText] = Entry(
            translatedText: translatedText,
            expiresAt: now.addingTimeInterval(ttlSeconds),
            lastAccess: now
        )
        if storage.count > maxEntries {
            evictOldest()
        }
    }

    public func clear() {
        storage.removeAll()
    }

    public var count: Int {
        storage.count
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
