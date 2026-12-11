use super::service::TranslationOutput;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Phase {
    Editing,
    Translating { source_text: String },
    Preview(TranslationOutput),
    Error { source_text: String, message: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    None,
    RequestTranslation(String),
    Commit { text: String, force_auto_send: bool },
    Dismiss,
}

/// Pure 2-step staging bar state machine:
/// `Editing` --(confirm 1)--> `Translating` --(ok)--> `Preview` --(confirm 2)--> `Commit`
#[derive(Debug, Clone)]
pub struct StagingStateMachine {
    pub input_text: String,
    pub phase: Phase,
}

impl Default for StagingStateMachine {
    fn default() -> Self {
        Self::new()
    }
}

impl StagingStateMachine {
    pub fn new() -> Self {
        Self {
            input_text: String::new(),
            phase: Phase::Editing,
        }
    }

    pub fn reset(&mut self) {
        self.input_text.clear();
        self.phase = Phase::Editing;
    }

    pub fn invalidate_preview_for_retranslate(&mut self) {
        self.phase = Phase::Editing;
    }

    pub fn update_input_text(&mut self, new_text: String) {
        if new_text != self.input_text {
            self.input_text = new_text;
            self.phase = Phase::Editing;
        }
    }

    pub fn handle_confirm(&mut self, force_auto_send: bool) -> Effect {
        let trimmed = self.input_text.trim().to_string();
        match &self.phase {
            Phase::Editing | Phase::Error { .. } => {
                if trimmed.is_empty() {
                    return Effect::None;
                }
                self.phase = Phase::Translating {
                    source_text: trimmed.clone(),
                };
                Effect::RequestTranslation(trimmed)
            }
            Phase::Translating { .. } => Effect::None,
            Phase::Preview(output) => {
                if output.translated_text.is_empty() {
                    return Effect::None;
                }
                let text = output.translated_text.clone();
                self.reset();
                Effect::Commit {
                    text,
                    force_auto_send,
                }
            }
        }
    }

    pub fn handle_translation_success(&mut self, output: TranslationOutput, source_text: &str) {
        if let Phase::Translating {
            source_text: expected,
        } = &self.phase
        {
            if expected == source_text {
                self.phase = Phase::Preview(output);
            }
        }
    }

    pub fn handle_translation_failure(&mut self, message: String, source_text: &str) {
        if let Phase::Translating {
            source_text: expected,
        } = &self.phase
        {
            if expected == source_text {
                self.phase = Phase::Error {
                    source_text: source_text.to_string(),
                    message,
                };
            }
        }
    }

    pub fn handle_escape(&mut self) -> Effect {
        self.reset();
        Effect::Dismiss
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::config::TranslationEngine;
    use crate::core::languages::Language;

    #[test]
    fn two_step_confirm_and_stale_guard() {
        let mut sm = StagingStateMachine::new();
        sm.update_input_text("晚上见".into());

        assert_eq!(
            sm.handle_confirm(false),
            Effect::RequestTranslation("晚上见".into())
        );
        // Premature second confirm while translating is ignored
        assert_eq!(sm.handle_confirm(false), Effect::None);

        let out = TranslationOutput {
            source_text: "晚上见".into(),
            translated_text: "See you tonight".into(),
            detected_source_language: Some("ZH".into()),
            detected_language: Some(Language::ZhHans),
            source_language: Language::ZhHans,
            target_language: Language::En,
            engine: TranslationEngine::Deepl,
            dictionary_details: None,
            from_cache: false,
            latency_ms: 85,
        };
        sm.handle_translation_success(out.clone(), "晚上见");
        assert_eq!(sm.phase, Phase::Preview(out));

        assert_eq!(
            sm.handle_confirm(true),
            Effect::Commit {
                text: "See you tonight".into(),
                force_auto_send: true
            }
        );
        assert_eq!(sm.phase, Phase::Editing);
    }
}
