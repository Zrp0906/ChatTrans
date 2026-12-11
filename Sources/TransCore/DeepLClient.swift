import Foundation

/// Languages supported by DeepL API v2 for selectable source & target translation.
public enum DeepLLanguage: String, CaseIterable, Codable, Identifiable, Sendable, Hashable {
    case auto = "auto"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case fr = "fr"
    case de = "de"
    case es = "es"
    case ru = "ru"
    case pt = "pt"
    case it = "it"

    public var id: String { rawValue }

    /// Concrete target languages (excluding `.auto`).
    public static var targetLanguages: [DeepLLanguage] {
        allCases.filter { $0 != .auto }
    }

    public var displayName: String {
        switch self {
        case .auto: return "自动检测"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "英语"
        case .ja: return "日语"
        case .ko: return "韩语"
        case .fr: return "法语"
        case .de: return "德语"
        case .es: return "西班牙语"
        case .ru: return "俄语"
        case .pt: return "葡萄牙语"
        case .it: return "意大利语"
        }
    }

    public var shortName: String {
        switch self {
        case .auto: return "自动"
        case .zhHans: return "中"
        case .zhHant: return "繁"
        case .en: return "EN"
        case .ja: return "JA"
        case .ko: return "KO"
        case .fr: return "FR"
        case .de: return "DE"
        case .es: return "ES"
        case .ru: return "RU"
        case .pt: return "PT"
        case .it: return "IT"
        }
    }

    public var deeplSourceCode: String? {
        switch self {
        case .auto: return nil
        case .zhHans, .zhHant: return "ZH"
        case .en: return "EN"
        case .ja: return "JA"
        case .ko: return "KO"
        case .fr: return "FR"
        case .de: return "DE"
        case .es: return "ES"
        case .ru: return "RU"
        case .pt: return "PT"
        case .it: return "IT"
        }
    }

    public var deeplTargetCode: String {
        switch self {
        case .auto, .zhHans: return "ZH-HANS"
        case .zhHant: return "ZH-HANT"
        case .en: return "EN-US"
        case .ja: return "JA"
        case .ko: return "KO"
        case .fr: return "FR"
        case .de: return "DE"
        case .es: return "ES"
        case .ru: return "RU"
        case .pt: return "PT-BR"
        case .it: return "IT"
        }
    }

    public var youdaoCode: String {
        switch self {
        case .auto: return "auto"
        case .zhHans: return "zh-CHS"
        case .zhHant: return "zh-CHT"
        case .en: return "en"
        case .ja: return "ja"
        case .ko: return "ko"
        case .fr: return "fr"
        case .de: return "de"
        case .es: return "es"
        case .ru: return "ru"
        case .pt: return "pt"
        case .it: return "it"
        }
    }

    public static func fromYoudaoCode(_ raw: String?) -> DeepLLanguage? {
        guard let raw else { return nil }
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "zh-chs", "zh", "zh-cn": return .zhHans
        case "zh-cht", "zh-tw", "zh-hk": return .zhHant
        case "en": return .en
        case "ja": return .ja
        case "ko": return .ko
        case "fr": return .fr
        case "de": return .de
        case "es": return .es
        case "ru": return .ru
        case "pt": return .pt
        case "it": return .it
        default: return nil
        }
    }

    public static func fromDeepLCode(_ raw: String?) -> DeepLLanguage? {
        guard let raw else { return nil }
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch norm {
        case "ZH", "ZH-HANS": return .zhHans
        case "ZH-HANT": return .zhHant
        case "EN", "EN-US", "EN-GB": return .en
        case "JA": return .ja
        case "KO": return .ko
        case "FR": return .fr
        case "DE": return .de
        case "ES": return .es
        case "RU": return .ru
        case "PT", "PT-BR", "PT-PT": return .pt
        case "IT": return .it
        default: return nil
        }
    }
}

public enum TranslationDirection: String, Codable, Equatable, Sendable {
    /// Chinese -> English (EN-US)
    case toEnglish = "en"
    /// Auto-detected foreign language -> Simplified Chinese (ZH-HANS)
    case toChinese = "zh"

    public var sourceLanguage: DeepLLanguage {
        switch self {
        case .toEnglish: return .zhHans
        case .toChinese: return .auto
        }
    }

    public var targetLanguage: DeepLLanguage {
        switch self {
        case .toEnglish: return .en
        case .toChinese: return .zhHans
        }
    }

    public var deeplSourceLang: String? {
        sourceLanguage.deeplSourceCode
    }

    public var deeplTargetLang: String {
        targetLanguage.deeplTargetCode
    }

    public var targetBadge: String {
        switch self {
        case .toEnglish: return "EN"
        case .toChinese: return "中文"
        }
    }
}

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
    public let detectedSourceLanguage: String?
    public let sourceLanguage: DeepLLanguage
    public let targetLanguage: DeepLLanguage
    public let engine: TranslationEngine
    /// Optional dictionary phonetic + explains returned by Youdao for words/short phrases.
    public let dictionaryDetails: String?
    public let fromCache: Bool
    public let latencyMs: Int

    public init(
        sourceText: String,
        translatedText: String,
        detectedSourceLanguage: String? = nil,
        sourceLanguage: DeepLLanguage = .zhHans,
        targetLanguage: DeepLLanguage = .en,
        engine: TranslationEngine = .deepl,
        dictionaryDetails: String? = nil,
        fromCache: Bool = false,
        latencyMs: Int = 0
    ) {
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.detectedSourceLanguage = detectedSourceLanguage
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.engine = engine
        self.dictionaryDetails = dictionaryDetails
        self.fromCache = fromCache
        self.latencyMs = latencyMs
    }

    public var detectedLanguage: DeepLLanguage? {
        DeepLLanguage.fromDeepLCode(detectedSourceLanguage)
            ?? DeepLLanguage.fromYoudaoCode(detectedSourceLanguage)
    }

    public var directionBadgeText: String {
        let srcName = detectedLanguage?.shortName ?? sourceLanguage.shortName
        return "\(srcName) → \(targetLanguage.shortName)"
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
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 2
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

/// DeepL API v2 client supporting ZH -> EN-US (staging bar) and full selectable source/target languages (popup).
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

    /// Infer default translation direction for highlighted/selected text:
    /// predominantly Chinese -> English; otherwise (English/Japanese/Korean/etc.) -> Simplified Chinese.
    public static func inferDirection(for text: String) -> TranslationDirection {
        var cjkCount = 0
        var kanaOrHangulCount = 0
        var latinCount = 0

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) ||
               (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) {
                kanaOrHangulCount += 1
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                cjkCount += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latinCount += 1
            }
        }

        if kanaOrHangulCount > 0 {
            return .toChinese
        }
        if cjkCount > 0 && cjkCount * 2 >= latinCount {
            return .toEnglish
        }
        return .toChinese
    }

    public func buildURLRequest(
        text: String,
        source: DeepLLanguage,
        target: DeepLLanguage,
        apiKey: String,
        forcePro: Bool = false
    ) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw DeepLError.missingAPIKey
        }

        let url = Self.endpoint(forAPIKey: trimmedKey, forcePro: forcePro)

        struct RequestPayload: Encodable {
            let text: [String]
            let source_lang: String?
            let target_lang: String
        }

        let payload = RequestPayload(
            text: [text],
            source_lang: source.deeplSourceCode,
            target_lang: target.deeplTargetCode
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("DeepL-Auth-Key \(trimmedKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        return req
    }

    public func buildURLRequest(
        text: String,
        direction: TranslationDirection = .toEnglish,
        apiKey: String,
        forcePro: Bool = false
    ) throws -> URLRequest {
        try buildURLRequest(
            text: text,
            source: direction.sourceLanguage,
            target: direction.targetLanguage,
            apiKey: apiKey,
            forcePro: forcePro
        )
    }

    public func translate(
        text: String,
        source: DeepLLanguage,
        target: DeepLLanguage,
        apiKey: String,
        forcePro: Bool = false
    ) async throws -> TranslationOutput {
        let start = CFAbsoluteTimeGetCurrent()
        let request = try buildURLRequest(text: text, source: source, target: target, apiKey: apiKey, forcePro: forcePro)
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
            detectedSourceLanguage: first.detected_source_language,
            sourceLanguage: source,
            targetLanguage: target,
            fromCache: false,
            latencyMs: elapsedMs
        )
    }

    public func translate(
        text: String,
        direction: TranslationDirection,
        apiKey: String,
        forcePro: Bool = false
    ) async throws -> TranslationOutput {
        try await translate(
            text: text,
            source: direction.sourceLanguage,
            target: direction.targetLanguage,
            apiKey: apiKey,
            forcePro: forcePro
        )
    }

    public func translateZhToEn(
        text: String,
        apiKey: String,
        forcePro: Bool = false
    ) async throws -> TranslationOutput {
        try await translate(text: text, source: .zhHans, target: .en, apiKey: apiKey, forcePro: forcePro)
    }
}
