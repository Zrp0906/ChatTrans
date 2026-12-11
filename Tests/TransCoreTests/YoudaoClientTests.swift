import Foundation
import Testing
@testable import TransCore

@Suite("Youdao Client & Multi-Engine Tests")
struct YoudaoClientTests {
    @Test("Youdao v3 input truncation keeps <=20 chars verbatim and truncates >20 chars as head10+len+tail10")
    func truncateInputRule() {
        #expect(YoudaoClient.truncateInput("hello") == "hello")
        #expect(YoudaoClient.truncateInput("12345678901234567890") == "12345678901234567890")
        #expect(YoudaoClient.truncateInput("123456789012345678901") == "1234567890212345678901")

        let longChinese = "今天天气真好我们晚上一起去吃个火锅顺便聊聊项目进度吧"
        // 26 UTF-16 code units: first 10 ("今天天气真好我们晚上") + "26" + last 10 ("锅顺便聊聊项目进度吧")
        #expect(YoudaoClient.truncateInput(longChinese) == "今天天气真好我们晚上26锅顺便聊聊项目进度吧")

        // Emoji counts as 2 UTF-16 code units (matching Youdao Java/JS server length calculation):
        // "你好世界😊今天天气真好我们一起去吃饭吧！" -> 19 BMP chars + 1 emoji (2 UTF-16 units) = 21 UTF-16 units
        let emojiText = "你好世界😊今天天气真好我们一起去吃饭吧！"
        #expect(emojiText.utf16.count == 21)
        #expect(YoudaoClient.truncateInput(emojiText) == "你好世界😊今天天气21好我们一起去吃饭吧！")

        // Emoji straddling the UTF-16 index 10 boundary (indices 9 and 10) must emit "?" instead of U+FFFD
        let splitHeadEmoji = "123456789😊abcdefghijk"
        #expect(splitHeadEmoji.utf16.count == 22)
        #expect(YoudaoClient.truncateInput(splitHeadEmoji) == "123456789?22bcdefghijk")

        // Emoji straddling the tail boundary (last 10 units starts at low surrogate)
        let splitTailEmoji = "abcdefghijk😊123456789"
        #expect(splitTailEmoji.utf16.count == 22)
        #expect(YoudaoClient.truncateInput(splitTailEmoji) == "abcdefghij22?123456789")
    }

    @Test("Youdao v3 SHA-256 signature and form request match official specification")
    func buildURLRequestAndSignature() throws {
        let client = YoudaoClient(http: MockHTTPClient())
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let req = try client.buildURLRequest(
            text: "你好",
            source: .zhHans,
            target: .en,
            appKey: "myAppId",
            appSecret: "mySecret",
            salt: "fixed-salt",
            date: fixedDate
        )

        #expect(req.url == YoudaoClient.endpoint)
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded; charset=utf-8")

        let bodyStr = try #require(req.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(bodyStr.contains("from=zh-CHS"))
        #expect(bodyStr.contains("to=en"))
        #expect(bodyStr.contains("appKey=myAppId"))
        #expect(bodyStr.contains("salt=fixed-salt"))
        #expect(bodyStr.contains("signType=v3"))
        #expect(bodyStr.contains("curtime=1700000000"))

        let expectedSign = YoudaoClient.sha256Hex("myAppId你好fixed-salt1700000000mySecret")
        #expect(bodyStr.contains("sign=\(expectedSign)"))
    }

    @Test("Missing Youdao credentials throws missingCredentials")
    func missingCredentialsThrows() {
        let client = YoudaoClient(http: MockHTTPClient())
        #expect(throws: YoudaoError.missingCredentials) {
            _ = try client.buildURLRequest(text: "你好", source: .zhHans, target: .en, appKey: "", appSecret: "sec")
        }
        #expect(throws: YoudaoError.missingCredentials) {
            _ = try client.buildURLRequest(text: "你好", source: .zhHans, target: .en, appKey: "id", appSecret: "  ")
        }
    }

    @Test("Youdao response parses translation, detected language, and optional dictionary details")
    func parseSuccessWithDictionaryDetails() async throws {
        let mock = MockHTTPClient()
        mock.handler = { req in
            let json = """
            {
              "errorCode": "0",
              "l": "en2zh-CHS",
              "translation": ["你好"],
              "basic": {
                "us-phonetic": "həˈloʊ",
                "explains": ["int. 喂；哈罗", "n. 招呼"]
              }
            }
            """
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }

        let client = YoudaoClient(http: mock)
        let out = try await client.translate(
            text: "hello",
            source: .auto,
            target: .zhHans,
            appKey: "id",
            appSecret: "sec"
        )

        #expect(out.translatedText == "你好")
        #expect(out.engine == .youdao)
        #expect(out.detectedLanguage == .en)
        #expect(out.dictionaryDetails == "/həˈloʊ/\nint. 喂；哈罗\nn. 招呼")
    }

    @Test("Youdao non-zero errorCode maps to friendly YoudaoError")
    func parseYoudaoAPIError() async {
        let mock = MockHTTPClient()
        mock.handler = { req in
            let json = #"{"errorCode":"202"}"#
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }

        let client = YoudaoClient(http: mock)
        do {
            _ = try await client.translate(text: "hello", source: .en, target: .zhHans, appKey: "id", appSecret: "bad")
            Issue.record("Expected YoudaoError.apiError")
        } catch let err as YoudaoError {
            if case .apiError(let code, _) = err {
                #expect(code == "202")
            } else {
                Issue.record("Unexpected YoudaoError variant: \(err)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("TranslationService routes between DeepL and Youdao with isolated per-engine cache")
    func multiEngineRoutingAndCacheIsolation() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(fileURL: tmpDir.appendingPathComponent("config.json"))
        store.update {
            $0.activeEngine = .deepl
            $0.deeplAPIKey = "deepl-key:fx"
            $0.youdaoAppKey = "yd-id"
            $0.youdaoAppSecret = "yd-secret"
            $0.enablePhraseCache = true
        }

        let mock = MockHTTPClient()
        mock.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if req.url == YoudaoClient.endpoint {
                let json = #"{"errorCode":"0","l":"zh-CHS2en","translation":["Youdao Hello"]}"#
                return (Data(json.utf8), resp)
            } else {
                let json = #"{"translations":[{"detected_source_language":"ZH","text":"DeepL Hello"}]}"#
                return (Data(json.utf8), resp)
            }
        }

        let service = TranslationService(configStore: store, http: mock, cache: PhraseCache())

        let deeplOut = try await service.translate("你好")
        #expect(deeplOut.translatedText == "DeepL Hello")
        #expect(deeplOut.engine == .deepl)

        let youdaoOut = try await service.translate("你好", overrideEngine: .youdao)
        #expect(youdaoOut.translatedText == "Youdao Hello")
        #expect(youdaoOut.engine == .youdao)
        #expect(mock.requestCount == 2)

        // Repeated Youdao call hits Youdao cache without colliding with DeepL cache
        let youdaoCached = try await service.translate("你好", overrideEngine: .youdao)
        #expect(youdaoCached.translatedText == "Youdao Hello")
        #expect(youdaoCached.fromCache == true)
        #expect(mock.requestCount == 2)
    }

    @Test("Cache hit preserves detected source language and Youdao dictionary details")
    func cacheHitPreservesMetadataAndDictionaryDetails() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(fileURL: tmpDir.appendingPathComponent("config.json"))
        store.update {
            $0.activeEngine = .youdao
            $0.youdaoAppKey = "yd-id"
            $0.youdaoAppSecret = "yd-secret"
            $0.enablePhraseCache = true
        }

        let mock = MockHTTPClient()
        mock.handler = { req in
            let json = """
            {
              "errorCode": "0",
              "l": "en2zh-CHS",
              "translation": ["发布"],
              "basic": {
                "us-phonetic": "rɪˈliːs",
                "explains": ["v. 发布；释放", "n. 版本"]
              }
            }
            """
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }

        let service = TranslationService(configStore: store, http: mock, cache: PhraseCache())

        let first = try await service.translate("release", source: .auto, target: .zhHans)
        #expect(first.fromCache == false)
        #expect(first.detectedLanguage == .en)
        #expect(first.dictionaryDetails == "/rɪˈliːs/\nv. 发布；释放\nn. 版本")

        let second = try await service.translate("release", source: .auto, target: .zhHans)
        #expect(second.fromCache == true)
        #expect(second.detectedLanguage == .en)
        #expect(second.dictionaryDetails == "/rɪˈliːs/\nv. 发布；释放\nn. 版本")
        #expect(mock.requestCount == 1)
    }
}
