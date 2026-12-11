use std::time::Instant;

use reqwest::Client;
use serde::{Deserialize, Serialize};
use thiserror::Error;

use super::config::TranslationEngine;
use super::languages::Language;
use super::service::TranslationOutput;

pub const FREE_ENDPOINT: &str = "https://api-free.deepl.com/v2/translate";
pub const PRO_ENDPOINT: &str = "https://api.deepl.com/v2/translate";

#[derive(Debug, Error)]
pub enum DeepLError {
    #[error("请先在偏好设置中填写 DeepL API Key")]
    MissingApiKey,
    #[error("DeepL API Key 无效或权限不足（HTTP 403）")]
    Unauthorized,
    #[error("DeepL 本月免费/订阅额度已用尽（HTTP 456）")]
    QuotaExceeded,
    #[error("请求过于频繁，请稍后重试（HTTP 429）")]
    RateLimited,
    #[error("DeepL 请求失败（HTTP {status}）：{message}")]
    Http { status: u16, message: String },
    #[error("DeepL 返回解析失败：{0}")]
    InvalidResponse(String),
    #[error("网络连接失败：{0}")]
    Network(String),
}

pub fn endpoint_for_key(api_key: &str, force_pro: bool) -> &'static str {
    if force_pro {
        return PRO_ENDPOINT;
    }
    if api_key.trim().ends_with(":fx") {
        FREE_ENDPOINT
    } else {
        PRO_ENDPOINT
    }
}

#[derive(Serialize)]
struct RequestPayload<'a> {
    text: [&'a str; 1],
    #[serde(skip_serializing_if = "Option::is_none")]
    source_lang: Option<&'static str>,
    target_lang: &'static str,
}

#[derive(Deserialize)]
struct ResponsePayload {
    translations: Vec<TranslationItem>,
}

#[derive(Deserialize)]
struct TranslationItem {
    text: String,
    detected_source_language: Option<String>,
}

pub async fn translate(
    http: &Client,
    text: &str,
    source: Language,
    target: Language,
    api_key: &str,
    force_pro: bool,
) -> Result<TranslationOutput, DeepLError> {
    let key = api_key.trim();
    if key.is_empty() {
        return Err(DeepLError::MissingApiKey);
    }

    let start = Instant::now();
    let url = endpoint_for_key(key, force_pro);
    let payload = RequestPayload {
        text: [text],
        source_lang: source.deepl_source_code(),
        target_lang: target.deepl_target_code(),
    };

    let resp = http
        .post(url)
        .header("Authorization", format!("DeepL-Auth-Key {key}"))
        .json(&payload)
        .send()
        .await
        .map_err(|e| DeepLError::Network(e.to_string()))?;

    let status = resp.status().as_u16();
    let body = resp
        .text()
        .await
        .map_err(|e| DeepLError::Network(e.to_string()))?;

    if !(200..=299).contains(&status) {
        return Err(match status {
            403 => DeepLError::Unauthorized,
            429 => DeepLError::RateLimited,
            456 => DeepLError::QuotaExceeded,
            _ => DeepLError::Http {
                status,
                message: if body.trim().is_empty() {
                    format!("HTTP {status}")
                } else {
                    body.trim().to_string()
                },
            },
        });
    }

    let decoded: ResponsePayload = serde_json::from_str(&body)
        .map_err(|_| DeepLError::InvalidResponse("JSON 格式异常".into()))?;

    let first = decoded
        .translations
        .into_iter()
        .next()
        .ok_or_else(|| DeepLError::InvalidResponse("返回译文为空".into()))?;

    let detected_lang = Language::from_detected_code(first.detected_source_language.as_deref());
    let latency_ms = start.elapsed().as_millis().max(1) as u64;

    Ok(TranslationOutput {
        source_text: text.to_string(),
        translated_text: first.text,
        detected_source_language: first.detected_source_language,
        detected_language: detected_lang,
        source_language: source,
        target_language: target,
        engine: TranslationEngine::Deepl,
        dictionary_details: None,
        from_cache: false,
        latency_ms,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoint_detects_free_vs_pro() {
        assert_eq!(endpoint_for_key("abcd-1234:fx", false), FREE_ENDPOINT);
        assert_eq!(endpoint_for_key("abcd-1234:fx", true), PRO_ENDPOINT);
        assert_eq!(endpoint_for_key("abcd-1234-pro", false), PRO_ENDPOINT);
    }
}
