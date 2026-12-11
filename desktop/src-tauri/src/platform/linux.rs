use std::env;
use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use super::{AnchorRect, InjectResult, PlatformCapabilities, TypingCallback};

/// Persistent clipboard holder so X11/Wayland selection ownership is NEVER dropped before paste or user Ctrl+V.
static CLIPBOARD: OnceLock<Mutex<Option<arboard::Clipboard>>> = OnceLock::new();
static PREVIOUS_X11_WINDOW: OnceLock<Mutex<Option<String>>> = OnceLock::new();

fn clipboard_slot() -> &'static Mutex<Option<arboard::Clipboard>> {
    CLIPBOARD.get_or_init(|| Mutex::new(None))
}

fn previous_window_slot() -> &'static Mutex<Option<String>> {
    PREVIOUS_X11_WINDOW.get_or_init(|| Mutex::new(None))
}

fn with_clipboard<T, F>(f: F) -> Result<T, String>
where
    F: FnOnce(&mut arboard::Clipboard) -> Result<T, String>,
{
    let mut guard = clipboard_slot()
        .lock()
        .map_err(|_| "剪贴板锁异常".to_string())?;
    if guard.is_none() {
        let cb = arboard::Clipboard::new().map_err(|e| e.to_string())?;
        *guard = Some(cb);
    }
    let cb = guard.as_mut().unwrap();
    f(cb)
}

fn is_wayland() -> bool {
    env::var("XDG_SESSION_TYPE")
        .map(|v| v.eq_ignore_ascii_case("wayland"))
        .unwrap_or(false)
        || env::var_os("WAYLAND_DISPLAY").is_some()
}

fn command_exists(name: &str) -> bool {
    Command::new("sh")
        .args(["-c", &format!("command -v {name} >/dev/null 2>&1")])
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

pub fn capabilities() -> PlatformCapabilities {
    if is_wayland() {
        let has_wtype = command_exists("wtype");
        PlatformCapabilities {
            os: "linux".to_string(),
            session: "wayland".to_string(),
            supports_typing_autopopup: false,
            supports_auto_paste: has_wtype,
            note: "当前为 Linux Wayland 会话：受 Wayland 安全模型限制，X11 全局快捷键在原生 Wayland 窗口下不可用，建议通过系统托盘左键、桌面环境自定义快捷键或切换 X11 会话使用；划词支持 wl-paste 选区。".to_string(),
        }
    } else {
        let has_xdotool = command_exists("xdotool");
        PlatformCapabilities {
            os: "linux".to_string(),
            session: "x11".to_string(),
            supports_typing_autopopup: false,
            supports_auto_paste: has_xdotool,
            note: if has_xdotool {
                "当前为 Linux X11 会话：支持 PRIMARY 零污染划词、光标跟随定位及无痕粘贴自动发送；按 Alt+Space 呼出暂存区、Alt+T 呼出主窗口。".to_string()
            } else {
                "当前为 Linux X11 会话：建议安装 xdotool 与 xclip 以启用自动粘贴与零剪贴板划词（未安装时译文将自动复制到剪贴板）。".to_string()
            },
        }
    }
}

pub fn start_typing_hook(_on_typing: TypingCallback) {}
pub fn stop_typing_hook() {}
pub fn set_typing_hook_armed(_armed: bool) {}
pub fn flush_and_replay_buffered_keys(_expected_hwnd: isize) {}
pub fn cancel_typing_handoff() {}
pub fn bring_window_to_front(_raw_hwnd: isize) {}

pub fn capture_previous_window() {
    if is_wayland() || !command_exists("xdotool") {
        return;
    }
    let Some(wid) = run_stdout_timeout("xdotool", &["getactivewindow"], Duration::from_millis(250))
    else {
        return;
    };
    if let Some(pid_str) =
        run_stdout_timeout("xdotool", &["getwindowpid", &wid], Duration::from_millis(250))
    {
        if pid_str.parse::<u32>().ok() == Some(std::process::id()) {
            return;
        }
    }
    if let Ok(mut guard) = previous_window_slot().lock() {
        *guard = Some(wid);
    }
}

pub fn restore_previous_window() {
    if is_wayland() || !command_exists("xdotool") {
        return;
    }
    let wid = previous_window_slot()
        .lock()
        .ok()
        .and_then(|g| g.clone());
    if let Some(wid) = wid {
        let _ = Command::new("xdotool")
            .args(["windowactivate", "--sync", &wid])
            .status();
    }
}

pub fn locate_active_anchor() -> Option<AnchorRect> {
    if is_wayland() || !command_exists("xdotool") {
        return None;
    }
    let stdout = run_stdout_timeout(
        "xdotool",
        &["getmouselocation", "--shell"],
        Duration::from_millis(250),
    )?;
    let mut x = None;
    let mut y = None;
    for line in stdout.lines() {
        if let Some(v) = line.strip_prefix("X=") {
            x = v.trim().parse::<i32>().ok();
        } else if let Some(v) = line.strip_prefix("Y=") {
            y = v.trim().parse::<i32>().ok();
        }
    }
    Some(AnchorRect {
        x: x?,
        y: y?,
        width: 40,
        height: 24,
    })
}

pub fn set_clipboard_text(text: &str) -> Result<(), String> {
    let arboard_res = with_clipboard(|cb| cb.set_text(text.to_string()).map_err(|e| e.to_string()));
    if arboard_res.is_ok() {
        return Ok(());
    }

    // Wayland fallback (e.g. GNOME without wlr-data-control) using wl-copy
    if is_wayland() && command_exists("wl-copy") {
        if let Ok(mut child) = Command::new("wl-copy")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(text.as_bytes());
            }
            if child.wait().map(|s| s.success()).unwrap_or(false) {
                return Ok(());
            }
        }
    }

    arboard_res
}

fn get_clipboard_text() -> Option<String> {
    if let Ok(txt) = with_clipboard(|cb| cb.get_text().map_err(|e| e.to_string())) {
        return Some(txt);
    }
    if is_wayland() && command_exists("wl-paste") {
        return run_stdout_timeout("wl-paste", &["--no-newline"], Duration::from_millis(450));
    }
    None
}

pub fn read_selected_text() -> Option<String> {
    let timeout = Duration::from_millis(450);

    // 1. Prefer PRIMARY selection (zero clipboard pollution on Linux!)
    if is_wayland() {
        if let Some(txt) = run_stdout_timeout("wl-paste", &["--primary", "--no-newline"], timeout) {
            return Some(txt);
        }
    } else {
        if let Some(txt) = run_stdout_timeout("xclip", &["-o", "-selection", "primary"], timeout) {
            return Some(txt);
        }
        if let Some(txt) = run_stdout_timeout("xsel", &["-o", "-p"], timeout) {
            return Some(txt);
        }
    }

    // 2. X11 Ctrl+C fallback via xdotool + lossless clipboard restore (persistent clipboard instance)
    if !is_wayland() && command_exists("xdotool") {
        let prev = with_clipboard(|cb| Ok(cb.get_text().ok())).ok().flatten();
        let _ = with_clipboard(|cb| cb.clear().map_err(|e| e.to_string()));

        let _ = Command::new("xdotool")
            .args(["key", "--clearmodifiers", "ctrl+c"])
            .status();

        let mut copied = None;
        for _ in 0..7 {
            thread::sleep(Duration::from_millis(20));
            if let Ok(t) = with_clipboard(|cb| cb.get_text().map_err(|e| e.to_string())) {
                let trimmed = t.trim();
                if !trimmed.is_empty() {
                    copied = Some(trimmed.to_string());
                    break;
                }
            }
        }

        if let Some(old) = prev {
            let _ = with_clipboard(|cb| cb.set_text(old).map_err(|e| e.to_string()));
        } else {
            let _ = with_clipboard(|cb| cb.clear().map_err(|e| e.to_string()));
        }
        if copied.is_some() {
            return copied;
        }
    }

    // 3. Final Wayland/fallback: read current clipboard text
    let txt = get_clipboard_text()?;
    let trimmed = txt.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

pub fn inject_text(text: &str, auto_send: bool, auto_send_ctrl_enter: bool) -> InjectResult {
    let prev_clipboard = get_clipboard_text();
    if set_clipboard_text(text).is_err() {
        return InjectResult {
            pasted: false,
            copied_only: false,
            message: Some("无法写入系统剪贴板".into()),
        };
    }

    let can_auto_paste = if is_wayland() {
        command_exists("wtype")
    } else {
        command_exists("xdotool")
    };

    if !can_auto_paste {
        return InjectResult {
            pasted: false,
            copied_only: true,
            message: Some("译文已复制到剪贴板，请按 Ctrl+V 粘贴".into()),
        };
    }

    restore_previous_window();
    thread::sleep(Duration::from_millis(75));

    let pasted_ok = if is_wayland() {
        let ok = Command::new("wtype")
            .args(["-M", "ctrl", "-k", "v", "-m", "ctrl"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if ok && auto_send {
            thread::sleep(Duration::from_millis(75));
            let args: &[&str] = if auto_send_ctrl_enter {
                &["-M", "ctrl", "-k", "Return", "-m", "ctrl"]
            } else {
                &["-k", "Return"]
            };
            let _ = Command::new("wtype").args(args).status();
        }
        ok
    } else {
        let ok = Command::new("xdotool")
            .args(["key", "--clearmodifiers", "ctrl+v"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if ok && auto_send {
            thread::sleep(Duration::from_millis(75));
            let send_key = if auto_send_ctrl_enter {
                "ctrl+Return"
            } else {
                "Return"
            };
            let _ = Command::new("xdotool")
                .args(["key", "--clearmodifiers", send_key])
                .status();
        }
        ok
    };

    if !pasted_ok {
        return InjectResult {
            pasted: false,
            copied_only: true,
            message: Some("译文已复制到剪贴板，请按 Ctrl+V 粘贴".into()),
        };
    }

    let injected = text.to_string();
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(380));
        if get_clipboard_text().as_deref() == Some(injected.as_str()) {
            if let Some(old) = prev_clipboard {
                let _ = set_clipboard_text(&old);
            } else {
                let _ = with_clipboard(|cb| cb.clear().map_err(|e| e.to_string()));
            }
        }
    });

    InjectResult {
        pasted: true,
        copied_only: false,
        message: None,
    }
}

/// Runs a subprocess and captures stdout with a hard deadline so a hung clipboard owner never blocks threads forever.
fn run_stdout_timeout(cmd: &str, args: &[&str], timeout: Duration) -> Option<String> {
    let mut child = Command::new(cmd)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;

    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                if !status.success() {
                    return None;
                }
                let mut buf = Vec::new();
                if let Some(mut out) = child.stdout.take() {
                    let _ = out.read_to_end(&mut buf);
                }
                let text = String::from_utf8_lossy(&buf);
                let trimmed = text.trim();
                return if trimmed.is_empty() {
                    None
                } else {
                    Some(trimmed.to_string())
                };
            }
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                thread::sleep(Duration::from_millis(12));
            }
            Err(_) => return None,
        }
    }
}
