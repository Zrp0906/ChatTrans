use std::time::{Instant, SystemTime, UNIX_EPOCH};

use reqwest::Client;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use thiserror::Error;
use uuid::Uuid;

use super::config::TranslationEngine;
use super::languages::Language;
use super::service::TranslationOutput;

pub const ENDPOINT: &str = "https://openapi.youdao.com/api";

#[derive(Debug, Error)]
pub enum YoudaoError {
    #[error("请先在偏好设置中填写有道智云应用 ID 与密钥")]
    MissingCredentials,
    #[error("有道翻译错误 [{code}]：{message}")]
    Api { code: String, message: String },
    #[error("有道翻译请求失败（HTTP {status}）：{message}")]
    Http { status: u16, message: String },
    #[error("有道翻译返回解析失败：{0}")]
    InvalidResponse(String),
    #[error("网络连接失败：{0}")]
    Network(String),
}

/// Official Youdao v3 input truncation using UTF-16 code units (matches Youdao Java server even with Emoji):
/// - if utf16 len <= 20: input = q
/// - if utf16 len > 20: input = first 10 UTF-16 units + len + last 10 UTF-16 units
/// Any unpaired UTF-16 surrogate split at the boundary becomes '?' to match Java `StandardCharsets.UTF_8`.
pub fn truncate_input(text: &str) -> String {
    let units: Vec<u16> = text.encode_utf16().collect();
    let len = units.len();
    if len <= 20 {
        return text.to_string();
    }
    let head = decode_utf16_java_utf8(&units[..10]);
    let tail = decode_utf16_java_utf8(&units[len - 10..]);
    format!("{head}{len}{tail}")
}

fn decode_utf16_java_utf8(units: &[u16]) -> String {
    let mut out = String::with_capacity(units.len());
    for res in std::char::decode_utf16(units.iter().copied()) {
        match res {
            Ok(ch) => out.push(ch),
            Err(_) => out.push('?'),
        }
    }
    out
}

pub fn sha256_hex(input: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input.as_bytes());
    let digest = hasher.finalize();
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn compute_signature(
    app_key: &str,
    text: &str,
    salt: &str,
    curtime: &str,
    app_secret: &str,
) -> String {
    let input = truncate_input(text);
    sha256_hex(&format!("{app_key}{input}{salt}{curtime}{app_secret}"))
}

pub fn parse_source_code(pair: Option<&str>) -> Option<String> {
    let raw = pair?;
    let (src, _) = raw.split_once('2')?;
    if src.is_empty() {
        None
    } else {
        Some(src.to_string())
    }
}

fn friendly_message(code: &str) -> &'static str {
    match code {
        "101" => "缺少必填参数",
        "102" => "不支持的语言类型",
        "103" => "翻译文本过长",
        "108" => "应用 ID（AppKey）无效",
        "110" => "该应用未绑定「文本翻译」服务，请在有道智云控制台绑定",
        "202" => "签名校验失败，请检查应用密钥（AppSecret）是否正确",
        "401" => "有道智云账户余额不足或已欠费",
        "411" => "访问频率受限，请稍后重试",
        _ => "请求失败，请检查有道智云配置",
    }
}

fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for &b in input.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn format_dictionary_details(phonetic: Option<&str>, explains: Option<&[String]>) -> Option<String> {
    let mut parts = Vec::new();
    if let Some(ph) = phonetic.map(str::trim).filter(|s| !s.is_empty()) {
        parts.push(format!("/{ph}/"));
    }
    if let Some(lines) = explains.filter(|l| !l.is_empty()) {
        parts.push(lines.join("\n"));
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join("\n"))
    }
}

#[derive(Deserialize)]
struct BasicDict {
    phonetic: Option<String>,
    #[serde(rename = "us-phonetic")]
    us_phonetic: Option<String>,
    #[serde(rename = "uk-phonetic")]
    uk_phonetic: Option<String>,
    explains: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct ResponsePayload {
    #[serde(rename = "errorCode")]
    error_code: String,
    translation: Option<Vec<String>>,
    l: Option<String>,
    basic: Option<BasicDict>,
}

pub async fn translate(
    http: &Client,
    text: &str,
    source: Language,
    target: Language,
    app_key: &str,
    app_secret: &str,
) -> Result<TranslationOutput, YoudaoError> {
    let key = app_key.trim();
    let secret = app_secret.trim();
    if key.is_empty() || secret.is_empty() {
        return Err(YoudaoError::MissingCredentials);
    }

    let start = Instant::now();
    let salt = Uuid::new_v4().to_string();
    let curtime = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
        .to_string();
    let sign = compute_signature(key, text, &salt, &curtime, secret);

    let params = [
        ("q", text),
        ("from", source.youdao_code()),
        ("to", target.youdao_code()),
        ("appKey", key),
        ("salt", salt.as_str()),
        ("sign", sign.as_str()),
        ("signType", "v3"),
        ("curtime", curtime.as_str()),
    ];
    let body_str: String = params
        .iter()
        .map(|(k, v)| format!("{}={}", percent_encode(k), percent_encode(v)))
        .collect::<Vec<_>>()
        .join("&");

    let resp = http
        .post(ENDPOINT)
        .header(
            "Content-Type",
            "application/x-www-form-urlencoded; charset=utf-8",
        )
        .body(body_str)
        .send()
        .await
        .map_err(|e| YoudaoError::Network(e.to_string()))?;

    let status = resp.status().as_u16();
    let body = resp
        .text()
        .await
        .map_err(|e| YoudaoError::Network(e.to_string()))?;

    if !(200..=299).contains(&status) {
        return Err(YoudaoError::Http {
            status,
            message: if body.trim().is_empty() {
                format!("HTTP {status}")
            } else {
                body.trim().to_string()
            },
        });
    }

    let decoded: ResponsePayload = serde_json::from_str(&body)
        .map_err(|_| YoudaoError::InvalidResponse("JSON 格式异常".into()))?;

    if decoded.error_code != "0" {
        return Err(YoudaoError::Api {
            message: friendly_message(&decoded.error_code).to_string(),
            code: decoded.error_code,
        });
    }

    let lines = decoded
        .translation
        .filter(|v| !v.is_empty())
        .ok_or_else(|| YoudaoError::InvalidResponse("返回译文为空".into()))?;
    let translated_text = lines.join("\n");
    let detected_code = parse_source_code(decoded.l.as_deref());
    let detected_language = Language::from_detected_code(detected_code.as_deref());
    let dictionary_details = decoded.basic.as_ref().and_then(|b| {
        let ph = b
            .us_phonetic
            .as_deref()
            .or(b.phonetic.as_deref())
            .or(b.uk_phonetic.as_deref());
        format_dictionary_details(ph, b.explains.as_deref())
    });

    let latency_ms = start.elapsed().as_millis().max(1) as u64;

    Ok(TranslationOutput {
        source_text: text.to_string(),
        translated_text,
        detected_source_language: detected_code,
        detected_language,
        source_language: source,
        target_language: target,
        engine: TranslationEngine::Youdao,
        dictionary_details,
        from_cache: false,
        latency_ms,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncates_using_utf16_length_including_emoji() {
        assert_eq!(truncate_input("hello"), "hello");
        assert_eq!(
            truncate_input("12345678901234567890"),
            "12345678901234567890"
        );
        assert_eq!(
            truncate_input("123456789012345678901"),
            "1234567890212345678901"
        );
        let long_cn = "今天天气真好我们晚上一起去吃个火锅顺便聊聊项目进度吧";
        assert_eq!(truncate_input(long_cn), "今天天气真好我们晚上26锅顺便聊聊项目进度吧");

        let emoji = "你好世界😊今天天气真好我们一起去吃饭吧！";
        assert_eq!(emoji.encode_utf16().count(), 21);
        assert_eq!(truncate_input(emoji), "你好世界😊今天天气21好我们一起去吃饭吧！");

        // Emoji straddling UTF-16 index 10 boundary (indices 9..11) -> '?' matching Java UTF-8
        let split_head = "123456789😊abcdefghijk";
        assert_eq!(split_head.encode_utf16().count(), 22);
        assert_eq!(truncate_input(split_head), "123456789?22bcdefghijk");

        let split_tail = "abcdefghijk😊123456789";
        assert_eq!(split_tail.encode_utf16().count(), 22);
        assert_eq!(truncate_input(split_tail), "abcdefghij22?123456789");
    }

    #[test]
    fn computes_v3_signature_and_parses_lang_pair() {
        let sig = compute_signature("myAppId", "你好", "fixed-salt", "1700000000", "mySecret");
        assert_eq!(sig, sha256_hex("myAppId你好fixed-salt1700000000mySecret"));
        assert_eq!(parse_source_code(Some("en2zh-CHS")).as_deref(), Some("en"));
        assert_eq!(
            parse_source_code(Some("zh-CHS2en")).as_deref(),
            Some("zh-CHS")
        );
    }
}
