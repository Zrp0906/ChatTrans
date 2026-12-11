use std::sync::Arc;

use serde::{Deserialize, Serialize};

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "windows")]
mod windows;
#[cfg(not(any(target_os = "windows", target_os = "linux")))]
mod fallback;

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnchorRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlatformCapabilities {
    pub os: String,
    pub session: String,
    pub supports_typing_autopopup: bool,
    pub supports_auto_paste: bool,
    pub note: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InjectResult {
    pub pasted: bool,
    pub copied_only: bool,
    pub message: Option<String>,
}

pub type TypingCallback = Arc<dyn Fn(Option<AnchorRect>) + Send + Sync>;

pub fn capabilities() -> PlatformCapabilities {
    #[cfg(target_os = "windows")]
    {
        windows::capabilities()
    }
    #[cfg(target_os = "linux")]
    {
        linux::capabilities()
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        fallback::capabilities()
    }
}

pub fn start_typing_hook(on_typing: TypingCallback) {
    #[cfg(target_os = "windows")]
    windows::start_typing_hook(on_typing);
    #[cfg(target_os = "linux")]
    linux::start_typing_hook(on_typing);
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::start_typing_hook(on_typing);
}

pub fn stop_typing_hook() {
    #[cfg(target_os = "windows")]
    windows::stop_typing_hook();
    #[cfg(target_os = "linux")]
    linux::stop_typing_hook();
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::stop_typing_hook();
}

pub fn set_typing_hook_armed(armed: bool) {
    #[cfg(target_os = "windows")]
    windows::set_typing_hook_armed(armed);
    #[cfg(target_os = "linux")]
    linux::set_typing_hook_armed(armed);
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::set_typing_hook_armed(armed);
}

pub fn flush_and_replay_buffered_keys(expected_hwnd: isize) {
    #[cfg(target_os = "windows")]
    windows::flush_and_replay_buffered_keys(expected_hwnd);
    #[cfg(target_os = "linux")]
    linux::flush_and_replay_buffered_keys(expected_hwnd);
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::flush_and_replay_buffered_keys(expected_hwnd);
}

pub fn cancel_typing_handoff() {
    #[cfg(target_os = "windows")]
    windows::cancel_typing_handoff();
    #[cfg(target_os = "linux")]
    linux::cancel_typing_handoff();
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::cancel_typing_handoff();
}

pub fn capture_previous_window() {
    #[cfg(target_os = "windows")]
    windows::capture_previous_window();
    #[cfg(target_os = "linux")]
    linux::capture_previous_window();
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::capture_previous_window();
}

pub fn bring_window_to_front(raw_hwnd: isize) {
    #[cfg(target_os = "windows")]
    windows::bring_window_to_front(raw_hwnd);
    #[cfg(target_os = "linux")]
    linux::bring_window_to_front(raw_hwnd);
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::bring_window_to_front(raw_hwnd);
}

pub fn locate_active_anchor() -> Option<AnchorRect> {
    #[cfg(target_os = "windows")]
    {
        windows::locate_active_anchor()
    }
    #[cfg(target_os = "linux")]
    {
        linux::locate_active_anchor()
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        fallback::locate_active_anchor()
    }
}

pub fn read_selected_text() -> Option<String> {
    #[cfg(target_os = "windows")]
    {
        windows::read_selected_text()
    }
    #[cfg(target_os = "linux")]
    {
        linux::read_selected_text()
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        fallback::read_selected_text()
    }
}

pub fn set_clipboard_text(text: &str) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        windows::set_clipboard_text(text)
    }
    #[cfg(target_os = "linux")]
    {
        linux::set_clipboard_text(text)
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        fallback::set_clipboard_text(text)
    }
}

pub fn inject_text(text: &str, auto_send: bool, auto_send_ctrl_enter: bool) -> InjectResult {
    #[cfg(target_os = "windows")]
    {
        windows::inject_text(text, auto_send, auto_send_ctrl_enter)
    }
    #[cfg(target_os = "linux")]
    {
        linux::inject_text(text, auto_send, auto_send_ctrl_enter)
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        fallback::inject_text(text, auto_send, auto_send_ctrl_enter)
    }
}

pub fn restore_previous_window() {
    #[cfg(target_os = "windows")]
    windows::restore_previous_window();
    #[cfg(target_os = "linux")]
    linux::restore_previous_window();
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    fallback::restore_previous_window();
}
