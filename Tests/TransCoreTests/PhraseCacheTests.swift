import Foundation
import Testing
@testable import TransCore

@Suite("Phrase Cache & Config Tests")
struct PhraseCacheTests {
    @Test("Cache hits before TTL and expires after TTL")
    func cacheHitAndExpiry() async {
        let cache = PhraseCache(maxEntries: 10, ttlSeconds: 60)
        let t0 = Date(timeIntervalSince1970: 1_000)

        await cache.set("Thanks!", for: "谢谢", now: t0)

        let hit = await cache.get("谢谢", now: t0.addingTimeInterval(30))
        #expect(hit == "Thanks!")

        let expired = await cache.get("谢谢", now: t0.addingTimeInterval(61))
        #expect(expired == nil)
    }

    @Test("LRU eviction keeps recently accessed phrase")
    func lruEvictionKeepsRecentlyUsedEntry() async {
        let cache = PhraseCache(maxEntries: 2, ttlSeconds: 300)
        let t0 = Date(timeIntervalSince1970: 2_000)

        await cache.set("A", for: "一", now: t0)
        await cache.set("B", for: "二", now: t0.addingTimeInterval(1))
        _ = await cache.get("一", now: t0.addingTimeInterval(2))
        await cache.set("C", for: "三", now: t0.addingTimeInterval(3))

        let val1 = await cache.get("一", now: t0.addingTimeInterval(4))
        let val2 = await cache.get("二", now: t0.addingTimeInterval(4))
        let val3 = await cache.get("三", now: t0.addingTimeInterval(4))

        #expect(val1 == "A")
        #expect(val2 == nil)
        #expect(val3 == "C")
    }

    @Test("TranslationService reuses local phrase cache on repeated text")
    func translationServiceUsesPhraseCache() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(fileURL: tmpDir.appendingPathComponent("config.json"))
        store.update {
            $0.deeplAPIKey = "valid-key:fx"
            $0.enablePhraseCache = true
        }

        let mock = MockHTTPClient()
        mock.handler = { req in
            let json = #"{"translations":[{"text":"Just a moment"}]}"#
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }

        let service = TranslationService(configStore: store, http: mock, cache: PhraseCache())

        let first = try await service.translate("稍等一下")
        #expect(first.translatedText == "Just a moment")
        #expect(first.fromCache == false)
        #expect(mock.requestCount == 1)

        let second = try await service.translate("  稍等一下  ")
        #expect(second.translatedText == "Just a moment")
        #expect(second.fromCache == true)
        #expect(mock.requestCount == 1)
    }

    @Test("ConfigStore persists settings and formats HotkeySpec")
    func configStorePersistenceAndHotkeyFormatting() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let file = tmpDir.appendingPathComponent("config.json")

        let writer = ConfigStore(fileURL: file)
        writer.update {
            $0.deeplAPIKey = "secret-key:fx"
            $0.confirmKey = .tab
            $0.deliveryMode = .insertAndSend
            $0.autoSendKey = .cmdEnter
            $0.isTranslationModeEnabled = false
            $0.stagingSourceLanguage = .zhHans
            $0.stagingTargetLanguage = .ja
        }

        let reader = ConfigStore(fileURL: file)
        #expect(reader.config.deeplAPIKey == "secret-key:fx")
        #expect(reader.config.confirmKey == .tab)
        #expect(reader.config.deliveryMode == .insertAndSend)
        #expect(reader.config.autoSendKey == .cmdEnter)
        #expect(reader.config.isTranslationModeEnabled == false)
        #expect(reader.config.stagingSourceLanguage == .zhHans)
        #expect(reader.config.stagingTargetLanguage == .ja)
        #expect(HotkeySpec.defaultTrigger.displayString == "⌥Space")
        #expect(HotkeySpec.defaultMainWindowHotkey.displayString == "⌥T")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = attrs[.posixPermissions] as? Int
        #expect(perms == 0o600)
    }

    @Test("ConfigStore stays backwards compatible with older config files")
    func configStoreBackwardsCompatibleDecoding() throws {
        let legacyJSON = #"{"deeplAPIKey":"old-key:fx","confirmKey":"enter"}"#
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.deeplAPIKey == "old-key:fx")
        #expect(decoded.isTranslationModeEnabled == true)
        #expect(decoded.stagingSourceLanguage == .zhHans)
        #expect(decoded.stagingTargetLanguage == .en)
        #expect(decoded.mainWindowHotkey == .defaultMainWindowHotkey)
    }

    @Test("ConfigStore.update skips observer broadcast when config did not change")
    func configStoreDeduplicatesNoOpUpdates() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = ConfigStore(fileURL: tmpDir.appendingPathComponent("config.json"))

        final class Counter: @unchecked Sendable { var value = 0 }
        let calls = Counter()
        store.addObserver { _ in calls.value += 1 }

        store.update { $0.activeEngine = .deepl } // unchanged default
        #expect(calls.value == 0)

        store.update { $0.activeEngine = .youdao }
        #expect(calls.value == 1)

        store.update { $0.activeEngine = .youdao } // unchanged again
        #expect(calls.value == 1)
    }
}
