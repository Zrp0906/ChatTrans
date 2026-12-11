use std::sync::Arc;
use std::time::Duration;

use reqwest::Client;
use serde::{Deserialize, Serialize};

use super::cache::{CachedTranslation, PhraseCache};
use super::config::{ConfigStore, TranslationEngine};
use super::deepl;
use super::languages::Language;
use super::youdao;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranslationOutput {
    pub source_text: String,
    pub translated_text: String,
    pub detected_source_language: Option<String>,
    pub detected_language: Option<Language>,
    pub source_language: Language,
    pub target_language: Language,
    pub engine: TranslationEngine,
    pub dictionary_details: Option<String>,
    pub from_cache: bool,
    pub latency_ms: u64,
}

/// Coordinates DeepL / Youdao engines with per-engine isolated bounded LRU+TTL caching.
pub struct TranslationService {
    http: Client,
    cache: PhraseCache,
    config_store: Arc<ConfigStore>,
}

impl TranslationService {
    pub fn new(config_store: Arc<ConfigStore>) -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(12))
            .connect_timeout(Duration::from_secs(6))
            .pool_max_idle_per_host(2)
            .build()
            .expect("failed to build reqwest client");
        Self {
            http,
            cache: PhraseCache::new(200, 3600),
            config_store,
        }
    }

    pub async fn translate(
        &self,
        raw_text: &str,
        source: Language,
        target: Language,
        override_engine: Option<TranslationEngine>,
        bypass_cache: bool,
    ) -> Result<TranslationOutput, String> {
        let cfg = self.config_store.get();
        let engine = override_engine.unwrap_or(cfg.active_engine);
        let trimmed = raw_text.trim();

        if trimmed.is_empty() {
            return Ok(TranslationOutput {
                source_text: String::new(),
                translated_text: String::new(),
                detected_source_language: None,
                detected_language: None,
                source_language: source,
                target_language: target,
                engine,
                dictionary_details: None,
                from_cache: true,
                latency_ms: 0,
            });
        }

        if source != Language::Auto && source == target {
            return Ok(TranslationOutput {
                source_text: trimmed.to_string(),
                translated_text: trimmed.to_string(),
                detected_source_language: source.deepl_source_code().map(str::to_string),
                detected_language: Some(source),
                source_language: source,
                target_language: target,
                engine,
                dictionary_details: None,
                from_cache: true,
                latency_ms: 0,
            });
        }

        let cache_key = format!(
            "{}|{}->{}|{}",
            engine.raw_name(),
            source.raw_code(),
            target.raw_code(),
            trimmed
        );

        if cfg.enable_phrase_cache && !bypass_cache {
            if let Some(hit) = self.cache.get(&cache_key) {
                let detected_code = hit
                    .detected_source_language
                    .or_else(|| source.deepl_source_code().map(str::to_string));
                let detected_lang = Language::from_detected_code(detected_code.as_deref());
                return Ok(TranslationOutput {
                    source_text: trimmed.to_string(),
                    translated_text: hit.translated_text,
                    detected_source_language: detected_code,
                    detected_language: detected_lang,
                    source_language: source,
                    target_language: target,
                    engine,
                    dictionary_details: hit.dictionary_details,
                    from_cache: true,
                    latency_ms: 0,
                });
            }
        }

        let result = match engine {
            TranslationEngine::Deepl => deepl::translate(
                &self.http,
                trimmed,
                source,
                target,
                cfg.trimmed_deepl_key(),
                cfg.force_pro_endpoint,
            )
            .await
            .map_err(|e| e.to_string())?,
            TranslationEngine::Youdao => youdao::translate(
                &self.http,
                trimmed,
                source,
                target,
                cfg.trimmed_youdao_key(),
                cfg.trimmed_youdao_secret(),
            )
            .await
            .map_err(|e| e.to_string())?,
        };

        if cfg.enable_phrase_cache {
            self.cache.set(
                cache_key,
                CachedTranslation {
                    translated_text: result.translated_text.clone(),
                    detected_source_language: result.detected_source_language.clone(),
                    dictionary_details: result.dictionary_details.clone(),
                },
            );
        }

        Ok(result)
    }

    pub async fn test_deepl(&self, api_key: &str, force_pro: bool) -> Result<TranslationOutput, String> {
        deepl::translate(
            &self.http,
            "你好，测试连接",
            Language::ZhHans,
            Language::En,
            api_key,
            force_pro,
        )
        .await
        .map_err(|e| e.to_string())
    }

    pub async fn test_youdao(&self, app_key: &str, app_secret: &str) -> Result<TranslationOutput, String> {
        youdao::translate(
            &self.http,
            "你好，测试连接",
            Language::ZhHans,
            Language::En,
            app_key,
            app_secret,
        )
        .await
        .map_err(|e| e.to_string())
    }

    pub fn clear_cache(&self) {
        self.cache.clear();
    }
}
