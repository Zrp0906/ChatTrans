import Foundation
import Testing
@testable import TransCore

final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    var handler: ((URLRequest) async throws -> (Data, URLResponse))?
    private(set) var lastRequest: URLRequest?
    private(set) var requestCount = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        requestCount += 1
        guard let handler else {
            throw DeepLError.networkError("No mock handler configured")
        }
        return try await handler(request)
    }
}

@Suite("DeepL Client Tests")
struct DeepLClientTests {
    @Test("Endpoint auto-detection distinguishes :fx Free vs Pro keys")
    func endpointAutoDetectionFreeVsPro() {
        #expect(DeepLClient.endpoint(forAPIKey: "abc-123:fx", forcePro: false) == DeepLClient.freeEndpoint)
        #expect(DeepLClient.endpoint(forAPIKey: "abc-123-pro-key", forcePro: false) == DeepLClient.proEndpoint)
        #expect(DeepLClient.endpoint(forAPIKey: "abc-123:fx", forcePro: true) == DeepLClient.proEndpoint)
    }

    @Test("Request builds proper headers and ZH -> EN-US JSON body")
    func buildURLRequestHeadersAndPayload() throws {
        let client = DeepLClient(http: MockHTTPClient())
        let req = try client.buildURLRequest(text: "明天见", apiKey: "  my-key:fx \n")

        #expect(req.url == DeepLClient.freeEndpoint)
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key my-key:fx")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let body = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["text"] as? [String] == ["明天见"])
        #expect(json["source_lang"] as? String == "ZH")
        #expect(json["target_lang"] as? String == "EN-US")
    }

    @Test("Blank API key throws missingAPIKey")
    func missingAPIKeyThrows() {
        let client = DeepLClient(http: MockHTTPClient())
        #expect(throws: DeepLError.missingAPIKey) {
            _ = try client.buildURLRequest(text: "你好", apiKey: "   ")
        }
    }

    @Test("Successful DeepL response parses translated text")
    func translateSuccessParsesResult() async throws {
        let mock = MockHTTPClient()
        mock.handler = { req in
            let json = #"{"translations":[{"detected_source_language":"ZH","text":"See you tomorrow"}]}"#
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }

        let client = DeepLClient(http: mock)
        let out = try await client.translateZhToEn(text: "明天见", apiKey: "test:fx")
        #expect(out.sourceText == "明天见")
        #expect(out.translatedText == "See you tomorrow")
        #expect(out.fromCache == false)
    }

    @Test("HTTP 403 / 429 / 456 map to friendly DeepLError cases")
    func httpStatusErrorMapping() async {
        let cases: [(Int, DeepLError)] = [
            (403, .unauthorized),
            (429, .rateLimited),
            (456, .quotaExceeded)
        ]

        for (code, expectedError) in cases {
            let mock = MockHTTPClient()
            mock.handler = { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
            let client = DeepLClient(http: mock)
            await #expect(throws: expectedError) {
                _ = try await client.translateZhToEn(text: "你好", apiKey: "k:fx")
            }
        }
    }

    @Test("Selection direction inference maps English/Japanese/Korean to Chinese and Chinese to English")
    func selectionDirectionInference() {
        #expect(DeepLClient.inferDirection(for: "See you tomorrow evening!") == .toChinese)
        #expect(DeepLClient.inferDirection(for: "明日の会議は何時ですか") == .toChinese)
        #expect(DeepLClient.inferDirection(for: "안녕하세요") == .toChinese)
        #expect(DeepLClient.inferDirection(for: "明天晚上一起吃饭吗") == .toEnglish)
        #expect(DeepLClient.inferDirection(for: "我用 Mac 写代码") == .toEnglish)
    }

    @Test("Foreign -> Chinese request omits source_lang and targets ZH-HANS")
    func buildToChineseRequest() throws {
        let client = DeepLClient(http: MockHTTPClient())
        let req = try client.buildURLRequest(text: "Good morning", direction: .toChinese, apiKey: "key:fx")
        let body = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["source_lang"] == nil)
        #expect(json["target_lang"] as? String == "ZH-HANS")
        #expect(json["text"] as? [String] == ["Good morning"])
    }

    @Test("Explicit source and target languages build matching DeepL codes")
    func buildExplicitMultiLanguageRequest() throws {
        let client = DeepLClient(http: MockHTTPClient())
        let req = try client.buildURLRequest(text: "Hello", source: .en, target: .ja, apiKey: "key:fx")
        let body = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["source_lang"] as? String == "EN")
        #expect(json["target_lang"] as? String == "JA")
        #expect(DeepLLanguage.fromDeepLCode("JA") == .ja)
        #expect(DeepLLanguage.fromDeepLCode("EN-US") == .en)
    }
}
