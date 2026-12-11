import Foundation

public enum DeepLError: LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case unauthorized
    case quotaExceeded
    case rateLimited
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "请先在偏好设置中填写 DeepL API Key"
        case .unauthorized:
            return "DeepL API Key 无效或权限不足（HTTP 403）"
        case .quotaExceeded:
            return "DeepL 本月免费/订阅额度已用尽（HTTP 456）"
        case .rateLimited:
            return "请求过于频繁，请稍后重试（HTTP 429）"
        case .httpError(let code, let message):
            return "DeepL 请求失败（HTTP \(code)）：\(message)"
        case .invalidResponse(let detail):
            return "DeepL 返回解析失败：\(detail)"
        case .networkError(let message):
            return "网络连接失败：\(message)"
        }
    }
}

public struct TranslationOutput: Equatable, Sendable {
    public let sourceText: String
    public let translatedText: String
    public let fromCache: Bool
    public let latencyMs: Int

    public init(
        sourceText: String,
        translatedText: String,
        fromCache: Bool = false,
        latencyMs: Int = 0
    ) {
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.fromCache = fromCache
        self.latencyMs = latencyMs
    }
}

public protocol HTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public final class URLSessionHTTPClient: HTTPClient, @unchecked Sendable {
    private let session: URLSession

    public init(timeoutInterval: TimeInterval = 10.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutInterval
        cfg.timeoutIntervalForResource = timeoutInterval + 5.0
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch let err as CancellationError {
            throw err
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch {
            throw DeepLError.networkError(error.localizedDescription)
        }
    }
}

/// DeepL API v2 client for Chinese (ZH) -> English (EN-US).
public struct DeepLClient: Sendable {
    public static let freeEndpoint = URL(string: "https://api-free.deepl.com/v2/translate")!
    public static let proEndpoint = URL(string: "https://api.deepl.com/v2/translate")!

    private let http: HTTPClient

    public init(http: HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    public static func endpoint(forAPIKey apiKey: String, forcePro: Bool) -> URL {
        if forcePro {
            return proEndpoint
        }
        return apiKey.hasSuffix(":fx") ? freeEndpoint : proEndpoint
    }

    public func buildURLRequest(text: String, apiKey: String, forcePro: Bool = false) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw DeepLError.missingAPIKey
        }

        let url = Self.endpoint(forAPIKey: trimmedKey, forcePro: forcePro)

        struct RequestPayload: Encodable {
            let text: [String]
            let source_lang: String
            let target_lang: String
        }

        let payload = RequestPayload(
            text: [text],
            source_lang: "ZH",
            target_lang: "EN-US"
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("DeepL-Auth-Key \(trimmedKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        return req
    }

    public func translateZhToEn(
        text: String,
        apiKey: String,
        forcePro: Bool = false
    ) async throws -> TranslationOutput {
        let start = CFAbsoluteTimeGetCurrent()
        let request = try buildURLRequest(text: text, apiKey: apiKey, forcePro: forcePro)
        let (data, response) = try await http.data(for: request)

        if let httpResp = response as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
            switch httpResp.statusCode {
            case 403:
                throw DeepLError.unauthorized
            case 429:
                throw DeepLError.rateLimited
            case 456:
                throw DeepLError.quotaExceeded
            default:
                let bodyText = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let msg = bodyText.isEmpty
                    ? HTTPURLResponse.localizedString(forStatusCode: httpResp.statusCode)
                    : bodyText
                throw DeepLError.httpError(statusCode: httpResp.statusCode, message: msg)
            }
        }

        struct ResponsePayload: Decodable {
            struct Translation: Decodable {
                let text: String
                let detected_source_language: String?
            }
            let translations: [Translation]
        }

        let decoded: ResponsePayload
        do {
            decoded = try JSONDecoder().decode(ResponsePayload.self, from: data)
        } catch {
            throw DeepLError.invalidResponse("JSON 格式异常")
        }

        guard let first = decoded.translations.first else {
            throw DeepLError.invalidResponse("返回译文为空")
        }

        let elapsedMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000))
        return TranslationOutput(
            sourceText: text,
            translatedText: first.text,
            fromCache: false,
            latencyMs: elapsedMs
        )
    }
}
