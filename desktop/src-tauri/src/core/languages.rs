use serde::{Deserialize, Serialize};

/// Languages supported across DeepL API v2 and Youdao Zhiyun API v3.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Language {
    #[serde(rename = "auto")]
    Auto,
    #[serde(rename = "zh-Hans")]
    ZhHans,
    #[serde(rename = "zh-Hant")]
    ZhHant,
    #[serde(rename = "en")]
    En,
    #[serde(rename = "ja")]
    Ja,
    #[serde(rename = "ko")]
    Ko,
    #[serde(rename = "fr")]
    Fr,
    #[serde(rename = "de")]
    De,
    #[serde(rename = "es")]
    Es,
    #[serde(rename = "ru")]
    Ru,
    #[serde(rename = "pt")]
    Pt,
    #[serde(rename = "it")]
    It,
}

impl Language {
    pub const ALL: &'static [Language] = &[
        Language::Auto,
        Language::ZhHans,
        Language::ZhHant,
        Language::En,
        Language::Ja,
        Language::Ko,
        Language::Fr,
        Language::De,
        Language::Es,
        Language::Ru,
        Language::Pt,
        Language::It,
    ];

    pub fn raw_code(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::ZhHans => "zh-Hans",
            Self::ZhHant => "zh-Hant",
            Self::En => "en",
            Self::Ja => "ja",
            Self::Ko => "ko",
            Self::Fr => "fr",
            Self::De => "de",
            Self::Es => "es",
            Self::Ru => "ru",
            Self::Pt => "pt",
            Self::It => "it",
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Self::Auto => "自动检测",
            Self::ZhHans => "简体中文",
            Self::ZhHant => "繁體中文",
            Self::En => "英语",
            Self::Ja => "日语",
            Self::Ko => "韩语",
            Self::Fr => "法语",
            Self::De => "德语",
            Self::Es => "西班牙语",
            Self::Ru => "俄语",
            Self::Pt => "葡萄牙语",
            Self::It => "意大利语",
        }
    }

    pub fn short_name(self) -> &'static str {
        match self {
            Self::Auto => "自动",
            Self::ZhHans => "中",
            Self::ZhHant => "繁",
            Self::En => "EN",
            Self::Ja => "JA",
            Self::Ko => "KO",
            Self::Fr => "FR",
            Self::De => "DE",
            Self::Es => "ES",
            Self::Ru => "RU",
            Self::Pt => "PT",
            Self::It => "IT",
        }
    }

    pub fn deepl_source_code(self) -> Option<&'static str> {
        match self {
            Self::Auto => None,
            Self::ZhHans | Self::ZhHant => Some("ZH"),
            Self::En => Some("EN"),
            Self::Ja => Some("JA"),
            Self::Ko => Some("KO"),
            Self::Fr => Some("FR"),
            Self::De => Some("DE"),
            Self::Es => Some("ES"),
            Self::Ru => Some("RU"),
            Self::Pt => Some("PT"),
            Self::It => Some("IT"),
        }
    }

    pub fn deepl_target_code(self) -> &'static str {
        match self {
            Self::Auto | Self::ZhHans => "ZH-HANS",
            Self::ZhHant => "ZH-HANT",
            Self::En => "EN-US",
            Self::Ja => "JA",
            Self::Ko => "KO",
            Self::Fr => "FR",
            Self::De => "DE",
            Self::Es => "ES",
            Self::Ru => "RU",
            Self::Pt => "PT-BR",
            Self::It => "IT",
        }
    }

    pub fn youdao_code(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::ZhHans => "zh-CHS",
            Self::ZhHant => "zh-CHT",
            Self::En => "en",
            Self::Ja => "ja",
            Self::Ko => "ko",
            Self::Fr => "fr",
            Self::De => "de",
            Self::Es => "es",
            Self::Ru => "ru",
            Self::Pt => "pt",
            Self::It => "it",
        }
    }

    pub fn from_deepl_code(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_uppercase().as_str() {
            "ZH" | "ZH-HANS" => Some(Self::ZhHans),
            "ZH-HANT" => Some(Self::ZhHant),
            "EN" | "EN-US" | "EN-GB" => Some(Self::En),
            "JA" => Some(Self::Ja),
            "KO" => Some(Self::Ko),
            "FR" => Some(Self::Fr),
            "DE" => Some(Self::De),
            "ES" => Some(Self::Es),
            "RU" => Some(Self::Ru),
            "PT" | "PT-BR" | "PT-PT" => Some(Self::Pt),
            "IT" => Some(Self::It),
            _ => None,
        }
    }

    pub fn from_youdao_code(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "zh-chs" | "zh" | "zh-cn" => Some(Self::ZhHans),
            "zh-cht" | "zh-tw" | "zh-hk" => Some(Self::ZhHant),
            "en" => Some(Self::En),
            "ja" => Some(Self::Ja),
            "ko" => Some(Self::Ko),
            "fr" => Some(Self::Fr),
            "de" => Some(Self::De),
            "es" => Some(Self::Es),
            "ru" => Some(Self::Ru),
            "pt" => Some(Self::Pt),
            "it" => Some(Self::It),
            _ => None,
        }
    }

    pub fn from_detected_code(raw: Option<&str>) -> Option<Self> {
        let code = raw?;
        Self::from_deepl_code(code).or_else(|| Self::from_youdao_code(code))
    }
}

/// Smart direction inference for selected text:
/// Japanese/Korean or English/Latin -> Simplified Chinese; predominantly Chinese -> English.
pub fn infer_selection_languages(text: &str) -> (Language, Language) {
    let mut cjk = 0usize;
    let mut kana_or_hangul = 0usize;
    let mut latin = 0usize;

    for ch in text.chars() {
        let v = ch as u32;
        if (0x3040..=0x309F).contains(&v)
            || (0x30A0..=0x30FF).contains(&v)
            || (0xAC00..=0xD7AF).contains(&v)
            || (0x1100..=0x11FF).contains(&v)
        {
            kana_or_hangul += 1;
        } else if (0x4E00..=0x9FFF).contains(&v) || (0x3400..=0x4DBF).contains(&v) {
            cjk += 1;
        } else if ch.is_ascii_alphabetic() {
            latin += 1;
        }
    }

    if kana_or_hangul > 0 {
        return (Language::Auto, Language::ZhHans);
    }
    if cjk > 0 && cjk * 2 >= latin {
        return (Language::ZhHans, Language::En);
    }
    (Language::Auto, Language::ZhHans)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn infers_selection_direction() {
        assert_eq!(
            infer_selection_languages("Are we still on for dinner tonight?"),
            (Language::Auto, Language::ZhHans)
        );
        assert_eq!(
            infer_selection_languages("今晚七点老地方见"),
            (Language::ZhHans, Language::En)
        );
        assert_eq!(
            infer_selection_languages("明日の会議について"),
            (Language::Auto, Language::ZhHans)
        );
        assert_eq!(
            infer_selection_languages("안녕하세요"),
            (Language::Auto, Language::ZhHans)
        );
    }
}
