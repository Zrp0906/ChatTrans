import CryptoKit
import Foundation

public enum YoudaoError: LocalizedError, Equatable, Sendable {
    case missingCredentials
    case apiError(code: String, message: String)
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials:
            return "请先在偏好设置中填写有道智云应用 ID 与密钥"
        case .apiError(let code, let message):
            return "有道翻译错误 [\(code)]：\(message)"
        case .httpError(let code, let message):
            return "有道翻译请求失败（HTTP \(code)）：\(message)"
        case .invalidResponse(let detail):
            return "有道翻译返回解析失败：\(detail)"
        }
    }
}

/// Official Youdao Zhiyun Text Translation API v3 (`https://openapi.youdao.com/api`, SHA-256 v3 signing).
public struct YoudaoClient: Sendable {
    public static let endpoint = URL(string: "https://openapi.youdao.com/api")!

    private let http: HTTPClient

    public init(http: HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    /// Official Youdao v3 input truncation (UTF-16 code-unit length matching Youdao's Java backend):
    /// if utf16.count <= 20: input = q
    /// if utf16.count > 20: input = first 10 UTF-16 code units + String(utf16.count) + last 10 UTF-16 code units.
    /// Any unpaired UTF-16 surrogate split at the boundary becomes "?" to match Java `StandardCharsets.UTF_8`.
    public static func truncateInput(_ text: String) -> String {
        let units = Array(text.utf16)
        let len = units.count
        guard len > 20 else { return text }
        let head = decodeUTF16MatchingJavaUTF8(units.prefix(10))
        let tail = decodeUTF16MatchingJavaUTF8(units.suffix(10))
        return "\(head)\(len)\(tail)"
    }

    private static func decodeUTF16MatchingJavaUTF8(_ slice: ArraySlice<UInt16>) -> String {
        var result = ""
        result.reserveCapacity(slice.count)
        var i = slice.startIndex
        while i < slice.endIndex {
            let u = slice[i]
            if (0xD800...0xDBFF).contains(u) {
                let nextIdx = slice.index(after: i)
                if nextIdx < slice.endIndex,
                   (0xDC00...0xDFFF).contains(slice[nextIdx]) {
                    let hi = UInt32(u - 0xD800)
                    let lo = UInt32(slice[nextIdx] - 0xDC00)
                    if let scalar = UnicodeScalar(0x10000 + (hi << 10) + lo) {
                        result.unicodeScalars.append(scalar)
                    } else {
                        result.append("?")
                    }
                    i = slice.index(after: nextIdx)
                    continue
                }
                result.append("?")
            } else if (0xDC00...0xDFFF).contains(u) {
                result.append("?")
            } else if let scalar = UnicodeScalar(u) {
                result.unicodeScalars.append(scalar)
            } else {
                result.append("?")
            }
            i = slice.index(after: i)
        }
        return result
    }

    public static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func computeSignature(
        appKey: String,
        text: String,
        salt: String,
        curtime: String,
        appSecret: String
    ) -> String {
        let input = truncateInput(text)
        return sha256Hex("\(appKey)\(input)\(salt)\(curtime)\(appSecret)")
    }

    public func buildURLRequest(
        text: String,
        source: DeepLLanguage,
        target: DeepLLanguage,
        appKey: String,
        appSecret: String,
        salt: String = UUID().uuidString,
        date: Date = Date()
    ) throws -> URLRequest {
        let trimmedKey = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty && !trimmedSecret.isEmpty else {
            throw YoudaoError.missingCredentials
        }

        let curtime = String(Int(date.timeIntervalSince1970))
        let sign = Self.computeSignature(
            appKey: trimmedKey,
            text: text,
            salt: salt,
            curtime: curtime,
            appSecret: trimmedSecret
        )

        let bodyString = Self.formURLEncode([
            ("q", text),
            ("from", source.youdaoCode),
            ("to", target.youdaoCode),
            ("appKey", trimmedKey),
            ("salt", salt),
            ("sign", sign),
            ("signType", "v3"),
            ("curtime", curtime)
        ])

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(bodyString.utf8)
        return req
    }

    public func translate(
        text: String,
        source: DeepLLanguage,
        target: DeepLLanguage,
        appKey: String,
        appSecret: String
    ) async throws -> TranslationOutput {
        let start = CFAbsoluteTimeGetCurrent()
        let req = try buildURLRequest(
            text: text,
            source: source,
            target: target,
            appKey: appKey,
            appSecret: appSecret
        )
        let (data, response) = try await http.data(for: req)

        if let httpResp = response as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
            let msg = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw YoudaoError.httpError(
                statusCode: httpResp.statusCode,
                message: msg.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: httpResp.statusCode) : msg
            )
        }

        struct ResponsePayload: Decodable {
            struct BasicDict: Decodable {
                let phonetic: String?
                let us_phonetic: String?
                let uk_phonetic: String?
                let explains: [String]?

                enum CodingKeys: String, CodingKey {
                    case phonetic
                    case us_phonetic = "us-phonetic"
                    case uk_phonetic = "uk-phonetic"
                    case explains
                }
            }
            let errorCode: String
            let translation: [String]?
            let l: String?
            let basic: BasicDict?
        }

        let decoded: ResponsePayload
        do {
            decoded = try JSONDecoder().decode(ResponsePayload.self, from: data)
        } catch {
            throw YoudaoError.invalidResponse("JSON 格式异常")
        }

        guard decoded.errorCode == "0" else {
            throw YoudaoError.apiError(
                code: decoded.errorCode,
                message: Self.friendlyMessage(forErrorCode: decoded.errorCode)
            )
        }

        guard let lines = decoded.translation, !lines.isEmpty else {
            throw YoudaoError.invalidResponse("返回译文为空")
        }

        let translated = lines.joined(separator: "\n")
        let detectedCode = Self.parseSourceLanguageCode(from: decoded.l)
        let dictDetails = Self.formatDictionaryDetails(
            phonetic: decoded.basic?.us_phonetic ?? decoded.basic?.phonetic ?? decoded.basic?.uk_phonetic,
            explains: decoded.basic?.explains
        )
        let elapsedMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000))

        return TranslationOutput(
            sourceText: text,
            translatedText: translated,
            detectedSourceLanguage: detectedCode,
            sourceLanguage: source,
            targetLanguage: target,
            engine: .youdao,
            dictionaryDetails: dictDetails,
            fromCache: false,
            latencyMs: elapsedMs
        )
    }

    /// Parses `"en2zh-CHS"` -> `"en"`, `"zh-CHS2en"` -> `"zh-CHS"`.
    public static func parseSourceLanguageCode(from pair: String?) -> String? {
        guard let pair, let range = pair.range(of: "2") else { return nil }
        let src = String(pair[..<range.lowerBound])
        return src.isEmpty ? nil : src
    }

    private static func formatDictionaryDetails(phonetic: String?, explains: [String]?) -> String? {
        var parts: [String] = []
        if let ph = phonetic?.trimmingCharacters(in: .whitespacesAndNewlines), !ph.isEmpty {
            parts.append("/\(ph)/")
        }
        if let explains, !explains.isEmpty {
            parts.append(explains.joined(separator: "\n"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func friendlyMessage(forErrorCode code: String) -> String {
        switch code {
        case "101": return "缺少必填参数"
        case "102": return "不支持的语言类型"
        case "103": return "翻译文本过长"
        case "108": return "应用 ID（AppKey）无效"
        case "110": return "该应用未绑定「文本翻译」服务，请在有道智云控制台绑定"
        case "202": return "签名校验失败，请检查应用密钥（AppSecret）是否正确"
        case "401": return "有道智云账户余额不足或已欠费"
        case "411": return "访问频率受限，请稍后重试"
        default: return "请求失败，请检查有道智云配置"
        }
    }

    private static func formURLEncode(_ params: [(String, String)]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        return params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}
