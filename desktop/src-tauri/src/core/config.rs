use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use super::languages::Language;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TranslationEngine {
    Deepl,
    Youdao,
}

impl Default for TranslationEngine {
    fn default() -> Self {
        Self::Deepl
    }
}

impl TranslationEngine {
    pub fn raw_name(self) -> &'static str {
        match self {
            Self::Deepl => "deepl",
            Self::Youdao => "youdao",
        }
    }

    pub fn next(self) -> Self {
        match self {
            Self::Deepl => Self::Youdao,
            Self::Youdao => Self::Deepl,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ConfirmKey {
    #[serde(rename = "enter")]
    Enter,
    #[serde(rename = "tab")]
    Tab,
    #[serde(rename = "space")]
    Space,
    #[serde(rename = "ctrl_enter")]
    CtrlEnter,
}

impl Default for ConfirmKey {
    fn default() -> Self {
        Self::Enter
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DeliveryMode {
    #[serde(rename = "insert_only")]
    InsertOnly,
    #[serde(rename = "insert_and_send")]
    InsertAndSend,
}

impl Default for DeliveryMode {
    fn default() -> Self {
        Self::InsertOnly
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AutoSendKey {
    #[serde(rename = "enter")]
    Enter,
    #[serde(rename = "ctrl_enter")]
    CtrlEnter,
}

impl Default for AutoSendKey {
    fn default() -> Self {
        Self::Enter
    }
}

fn default_true() -> bool {
    true
}

fn default_trigger_hotkey() -> String {
    "Alt+Space".to_string()
}

fn default_selection_hotkey() -> String {
    "Alt+D".to_string()
}

fn default_main_window_hotkey() -> String {
    "Alt+T".to_string()
}

fn default_staging_source() -> Language {
    Language::ZhHans
}

fn default_staging_target() -> Language {
    Language::En
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppConfig {
    #[serde(default)]
    pub active_engine: TranslationEngine,
    #[serde(default)]
    pub deepl_api_key: String,
    #[serde(default)]
    pub force_pro_endpoint: bool,
    #[serde(default)]
    pub youdao_app_key: String,
    #[serde(default)]
    pub youdao_app_secret: String,
    #[serde(default = "default_trigger_hotkey")]
    pub trigger_hotkey: String,
    #[serde(default)]
    pub confirm_key: ConfirmKey,
    #[serde(default)]
    pub delivery_mode: DeliveryMode,
    #[serde(default)]
    pub auto_send_key: AutoSendKey,
    #[serde(default = "default_true")]
    pub enable_phrase_cache: bool,
    #[serde(default = "default_true")]
    pub is_translation_mode_enabled: bool,
    #[serde(default = "default_true")]
    pub is_selection_translate_enabled: bool,
    #[serde(default = "default_selection_hotkey")]
    pub selection_hotkey: String,
    #[serde(default = "default_main_window_hotkey")]
    pub main_window_hotkey: String,
    #[serde(default = "default_staging_source")]
    pub staging_source_language: Language,
    #[serde(default = "default_staging_target")]
    pub staging_target_language: Language,
}

impl Default for AppConfig {
    fn default() -> Self {
        Self {
            active_engine: TranslationEngine::Deepl,
            deepl_api_key: String::new(),
            force_pro_endpoint: false,
            youdao_app_key: String::new(),
            youdao_app_secret: String::new(),
            trigger_hotkey: default_trigger_hotkey(),
            confirm_key: ConfirmKey::Enter,
            delivery_mode: DeliveryMode::InsertOnly,
            auto_send_key: AutoSendKey::Enter,
            enable_phrase_cache: true,
            is_translation_mode_enabled: true,
            is_selection_translate_enabled: true,
            selection_hotkey: default_selection_hotkey(),
            main_window_hotkey: default_main_window_hotkey(),
            staging_source_language: Language::ZhHans,
            staging_target_language: Language::En,
        }
    }
}

impl AppConfig {
    pub fn trimmed_deepl_key(&self) -> &str {
        self.deepl_api_key.trim()
    }

    pub fn trimmed_youdao_key(&self) -> &str {
        self.youdao_app_key.trim()
    }

    pub fn trimmed_youdao_secret(&self) -> &str {
        self.youdao_app_secret.trim()
    }

    pub fn is_engine_configured(&self, engine: TranslationEngine) -> bool {
        match engine {
            TranslationEngine::Deepl => !self.trimmed_deepl_key().is_empty(),
            TranslationEngine::Youdao => {
                !self.trimmed_youdao_key().is_empty() && !self.trimmed_youdao_secret().is_empty()
            }
        }
    }
}

/// Thread-safe JSON config store with owner-only file permissions (0600 on Unix) and no-op deduplication.
pub struct ConfigStore {
    file_path: PathBuf,
    inner: Mutex<AppConfig>,
    io_lock: Mutex<()>,
}

impl ConfigStore {
    pub fn new(file_path: Option<PathBuf>) -> Self {
        let path = file_path.unwrap_or_else(Self::default_path);
        let loaded = Self::load(&path).unwrap_or_default();
        Self {
            file_path: path,
            inner: Mutex::new(loaded),
            io_lock: Mutex::new(()),
        }
    }

    pub fn default_path() -> PathBuf {
        let base = dirs::config_dir()
            .or_else(dirs::home_dir)
            .unwrap_or_else(|| PathBuf::from("."));
        base.join("ChatTrans").join("config.json")
    }

    pub fn get(&self) -> AppConfig {
        self.inner.lock().unwrap().clone()
    }

    /// Mutates config and atomically saves ONLY if values actually changed.
    /// Returns `(updated_config, did_change)`.
    pub fn update<F>(&self, mutate: F) -> (AppConfig, bool)
    where
        F: FnOnce(&mut AppConfig),
    {
        let (next, changed) = {
            let mut guard = self.inner.lock().unwrap();
            let mut candidate = guard.clone();
            mutate(&mut candidate);
            if candidate == *guard {
                (guard.clone(), false)
            } else {
                *guard = candidate.clone();
                (candidate, true)
            }
        };

        if changed {
            self.save_latest();
        }
        (next, changed)
    }

    pub fn replace(&self, next: AppConfig) -> (AppConfig, bool) {
        self.update(|cfg| *cfg = next)
    }

    fn load(path: &PathBuf) -> Option<AppConfig> {
        let raw = fs::read_to_string(path).ok()?;
        serde_json::from_str(&raw).ok()
    }

    /// Serialized, atomic write creating the temp file directly with 0600 permissions on Unix before writing secrets.
    fn save_latest(&self) {
        let _io_guard = self.io_lock.lock().unwrap();
        let latest = self.get();

        let Some(parent) = self.file_path.parent() else {
            return;
        };
        let _ = fs::create_dir_all(parent);
        let Ok(json) = serde_json::to_string_pretty(&latest) else {
            return;
        };

        let tmp_path = parent.join(format!(".config-{}.tmp", uuid::Uuid::new_v4()));
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }

        let write_ok = match opts.open(&tmp_path) {
            Ok(mut file) => file.write_all(json.as_bytes()).is_ok() && file.flush().is_ok(),
            Err(_) => false,
        };

        if write_ok {
            if fs::rename(&tmp_path, &self.file_path).is_err() {
                // On Windows, fs::rename may fail if destination exists; remove destination and retry once.
                let _ = fs::remove_file(&self.file_path);
                if fs::rename(&tmp_path, &self.file_path).is_err() {
                    let _ = fs::remove_file(&tmp_path);
                }
            }
        } else {
            let _ = fs::remove_file(&tmp_path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_persists_and_deduplicates_noop() {
        let dir = std::env::temp_dir().join(format!("chattrans-test-{}", uuid::Uuid::new_v4()));
        let path = dir.join("config.json");

        let store = ConfigStore::new(Some(path.clone()));
        let (_, changed0) = store.update(|c| c.active_engine = TranslationEngine::Deepl);
        assert!(!changed0);

        let (_, changed1) = store.update(|c| {
            c.active_engine = TranslationEngine::Youdao;
            c.youdao_app_key = "id123".into();
            c.youdao_app_secret = "sec456".into();
            c.staging_target_language = Language::Ja;
        });
        assert!(changed1);

        let reloaded = ConfigStore::new(Some(path));
        let cfg = reloaded.get();
        assert_eq!(cfg.active_engine, TranslationEngine::Youdao);
        assert_eq!(cfg.staging_target_language, Language::Ja);
        assert!(cfg.is_engine_configured(TranslationEngine::Youdao));
        assert!(!cfg.is_engine_configured(TranslationEngine::Deepl));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn config_backwards_compatible_with_partial_json() {
        let partial = r#"{"deeplApiKey":"abc:fx","confirmKey":"tab"}"#;
        let parsed: AppConfig = serde_json::from_str(partial).unwrap();
        assert_eq!(parsed.deepl_api_key, "abc:fx");
        assert_eq!(parsed.confirm_key, ConfirmKey::Tab);
        assert_eq!(parsed.staging_source_language, Language::ZhHans);
        assert_eq!(parsed.staging_target_language, Language::En);
        assert_eq!(parsed.main_window_hotkey, "Alt+T");
        assert!(parsed.enable_phrase_cache);
    }
}
