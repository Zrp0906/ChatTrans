use super::{AnchorRect, InjectResult, PlatformCapabilities, TypingCallback};

pub fn capabilities() -> PlatformCapabilities {
    PlatformCapabilities {
        os: std::env::consts::OS.to_string(),
        session: "desktop-dev".to_string(),
        supports_typing_autopopup: false,
        supports_auto_paste: false,
        note: "macOS 推荐使用仓库根目录的原生 Swift 版（ChatTrans.app），desktop/ 跨平台版主要面向 Windows 与 Linux。".to_string(),
    }
}

pub fn start_typing_hook(_on_typing: TypingCallback) {}
pub fn stop_typing_hook() {}
pub fn set_typing_hook_armed(_armed: bool) {}
pub fn flush_and_replay_buffered_keys(_expected_hwnd: isize) {}
pub fn cancel_typing_handoff() {}
pub fn capture_previous_window() {}
pub fn restore_previous_window() {}
pub fn bring_window_to_front(_raw_hwnd: isize) {}
pub fn locate_active_anchor() -> Option<AnchorRect> {
    None
}

pub fn set_clipboard_text(text: &str) -> Result<(), String> {
    let mut cb = arboard::Clipboard::new().map_err(|e| e.to_string())?;
    cb.set_text(text.to_string()).map_err(|e| e.to_string())
}

pub fn read_selected_text() -> Option<String> {
    let mut cb = arboard::Clipboard::new().ok()?;
    let text = cb.get_text().ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

pub fn inject_text(text: &str, _auto_send: bool, _auto_send_ctrl_enter: bool) -> InjectResult {
    let _ = set_clipboard_text(text);
    InjectResult {
        pasted: false,
        copied_only: true,
        message: Some("译文已复制到剪贴板，请按粘贴键填入".into()),
    }
}
