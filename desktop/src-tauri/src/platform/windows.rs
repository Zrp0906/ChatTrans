use std::collections::HashSet;
use std::mem::size_of;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicIsize, AtomicU32, Ordering};
use std::sync::{Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{
    CloseHandle, HINSTANCE, HMODULE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM,
};
use windows::Win32::Graphics::Gdi::ClientToScreen;
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
};
use windows::Win32::System::Threading::{
    AttachThreadInput, GetCurrentProcessId, GetCurrentThreadId, OpenProcess,
    QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, SetWinEventHook, UnhookWinEvent, HWINEVENTHOOK,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP,
    VIRTUAL_KEY, VK_BACK, VK_CONTROL, VK_ESCAPE, VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN,
    VK_MENU, VK_OEM_1, VK_OEM_2, VK_OEM_4, VK_OEM_6, VK_OEM_7, VK_OEM_COMMA, VK_OEM_MINUS,
    VK_OEM_PERIOD, VK_OEM_PLUS, VK_RCONTROL, VK_RETURN, VK_RMENU, VK_RSHIFT, VK_RWIN, VK_SHIFT,
    VK_SPACE, VK_TAB,
};
use windows::Win32::UI::WindowsAndMessaging::{
    BringWindowToTop, CallNextHookEx, DispatchMessageW, GetClassNameW, GetCursorPos,
    GetForegroundWindow, GetGUIThreadInfo, GetMessageW, GetWindowLongW, GetWindowRect,
    GetWindowThreadProcessId, PostThreadMessageW, SendMessageTimeoutW, SetForegroundWindow,
    SetWindowsHookExW, TranslateMessage, UnhookWindowsHookEx, EVENT_OBJECT_FOCUS,
    EVENT_SYSTEM_FOREGROUND, GUITHREADINFO, GWL_STYLE, HHOOK, KBDLLHOOKSTRUCT, MSG, MSLLHOOKSTRUCT,
    SMTO_ABORTIFHUNG, WH_KEYBOARD_LL, WH_MOUSE_LL, WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS,
    WM_KEYDOWN, WM_KEYUP, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_QUIT, WM_SYSKEYDOWN, WM_SYSKEYUP,
};

use super::{AnchorRect, InjectResult, PlatformCapabilities, TypingCallback};

/// Tag stamped on all synthetic SendInput events so our WH_KEYBOARD_LL hook never re-intercepts them.
const SYNTHETIC_EVENT_TAG: usize = 0x4354_5253; // "CTRS"
const ES_PASSWORD: i32 = 0x0020;
const EM_GETPASSWORDCHAR: u32 = 0x00D2;

#[derive(Clone, Copy)]
struct BufferedKey {
    vk: u16,
    shift: bool,
}

#[derive(Clone, Copy)]
struct ClickAnchor {
    hwnd: isize,
    x: i32,
    y: i32,
    timestamp: Instant,
}

#[derive(Clone, Copy)]
struct CachedUiaAnchor {
    hwnd: isize,
    rect: AnchorRect,
    timestamp: Instant,
}

#[derive(Default)]
struct AnchorState {
    last_click: Option<ClickAnchor>,
    cached_uia: Option<CachedUiaAnchor>,
}

#[derive(Default)]
struct ProbeSignal {
    generation: u64,
    stop: bool,
}

struct HookState {
    armed: bool,
    handing_off: bool,
    handoff_deadline: Option<Instant>,
    buffered: Vec<BufferedKey>,
    swallowed_vks: HashSet<u16>,
    callback: Option<TypingCallback>,
}

impl Default for HookState {
    fn default() -> Self {
        Self {
            armed: false,
            handing_off: false,
            handoff_deadline: None,
            buffered: Vec::new(),
            swallowed_vks: HashSet::new(),
            callback: None,
        }
    }
}

static HOOK_STATE: OnceLock<Mutex<HookState>> = OnceLock::new();
static ANCHOR_STATE: OnceLock<Mutex<AnchorState>> = OnceLock::new();
static PROBE_SIGNAL: OnceLock<(Mutex<ProbeSignal>, Condvar)> = OnceLock::new();

static HOOK_RUNNING: AtomicBool = AtomicBool::new(false);
static HOOK_ARMED_HINT: AtomicBool = AtomicBool::new(false);
/// Deny-only guard: `true` ONLY when foreground window is ChatTrans itself, a security/password app,
/// or a password input field. Default is `false` so typing staging works universally everywhere.
static SECURITY_BLOCKED: AtomicBool = AtomicBool::new(false);
static HOOK_THREAD_ID: AtomicU32 = AtomicU32::new(0);
static PREVIOUS_HWND: AtomicIsize = AtomicIsize::new(0);
static MOUSE_DOWN_X: AtomicI32 = AtomicI32::new(0);
static MOUSE_DOWN_Y: AtomicI32 = AtomicI32::new(0);
static CLIPBOARD_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn state() -> &'static Mutex<HookState> {
    HOOK_STATE.get_or_init(|| Mutex::new(HookState::default()))
}

fn anchor_state() -> &'static Mutex<AnchorState> {
    ANCHOR_STATE.get_or_init(|| Mutex::new(AnchorState::default()))
}

fn probe_signal() -> &'static (Mutex<ProbeSignal>, Condvar) {
    PROBE_SIGNAL.get_or_init(|| (Mutex::new(ProbeSignal::default()), Condvar::new()))
}

fn clipboard_lock() -> &'static Mutex<()> {
    CLIPBOARD_LOCK.get_or_init(|| Mutex::new(()))
}

fn signal_security_probe() {
    let (lock, cvar) = probe_signal();
    if let Ok(mut sig) = lock.try_lock() {
        sig.generation = sig.generation.wrapping_add(1);
        cvar.notify_one();
    } else if let Ok(mut sig) = lock.lock() {
        sig.generation = sig.generation.wrapping_add(1);
        cvar.notify_one();
    }
}

pub fn capabilities() -> PlatformCapabilities {
    PlatformCapabilities {
        os: "windows".to_string(),
        session: "win32".to_string(),
        supports_typing_autopopup: true,
        supports_auto_paste: true,
        note: "Windows 原生支持全局通用打字即弹（零轮询事件驱动）、密码框安全防护、光标/点击位置跟随及无痕粘贴自动发送，完整兼容浏览器、Electron 与微信/QQ等所有应用。".to_string(),
    }
}

pub fn start_typing_hook(on_typing: TypingCallback) {
    {
        let mut st = state().lock().unwrap();
        st.callback = Some(on_typing);
    }

    if HOOK_RUNNING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }

    SECURITY_BLOCKED.store(false, Ordering::SeqCst);
    {
        let (lock, _) = probe_signal();
        if let Ok(mut sig) = lock.lock() {
            sig.stop = false;
            sig.generation = sig.generation.wrapping_add(1);
        }
    }

    // 1. Event-driven background COM/UIA worker (0% idle CPU — sleeps on Condvar, only runs on focus/click/Tab!)
    thread::Builder::new()
        .name("chattrans-win-security-probe".into())
        .spawn(|| unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let automation: Option<IUIAutomation> =
                CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok();

            let (lock, cvar) = probe_signal();
            let mut last_seen_gen = 0u64;

            loop {
                let target_gen = {
                    let mut sig = match lock.lock() {
                        Ok(g) => g,
                        Err(_) => break,
                    };
                    while !sig.stop && sig.generation == last_seen_gen {
                        sig = match cvar.wait(sig) {
                            Ok(g) => g,
                            Err(_) => return,
                        };
                    }
                    if sig.stop {
                        break;
                    }
                    // Coalesce burst WinEvent/click triggers over a tiny 35ms window into one UIA check
                    let (sig, _) = match cvar.wait_timeout(sig, Duration::from_millis(35)) {
                        Ok(res) => res,
                        Err(_) => break,
                    };
                    if sig.stop {
                        break;
                    }
                    sig.generation
                };

                last_seen_gen = target_gen;

                if HOOK_ARMED_HINT.load(Ordering::Acquire) {
                    probe_security_and_anchor_off_hook(automation.as_ref());
                } else {
                    SECURITY_BLOCKED.store(false, Ordering::Release);
                }
            }

            drop(automation);
            CoUninitialize();
        })
        .ok();

    // 2. Unified message-pump hook thread: WH_KEYBOARD_LL + WH_MOUSE_LL + WinEvent foreground/focus hooks
    thread::Builder::new()
        .name("chattrans-win-hook".into())
        .spawn(|| unsafe {
            let tid = GetCurrentThreadId();
            HOOK_THREAD_ID.store(tid, Ordering::SeqCst);

            let kb_hook: HHOOK = match SetWindowsHookExW(
                WH_KEYBOARD_LL,
                Some(ll_keyboard_proc),
                HINSTANCE::default(),
                0,
            ) {
                Ok(h) => h,
                Err(_) => {
                    let (lock, cvar) = probe_signal();
                    if let Ok(mut sig) = lock.lock() {
                        sig.stop = true;
                        cvar.notify_all();
                    }
                    HOOK_RUNNING.store(false, Ordering::SeqCst);
                    HOOK_THREAD_ID.store(0, Ordering::SeqCst);
                    return;
                }
            };

            let mouse_hook =
                SetWindowsHookExW(WH_MOUSE_LL, Some(ll_mouse_proc), HINSTANCE::default(), 0).ok();

            let fg_event_hook: HWINEVENTHOOK = SetWinEventHook(
                EVENT_SYSTEM_FOREGROUND,
                EVENT_SYSTEM_FOREGROUND,
                HMODULE::default(),
                Some(win_event_proc),
                0,
                0,
                WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS,
            );

            let focus_event_hook: HWINEVENTHOOK = SetWinEventHook(
                EVENT_OBJECT_FOCUS,
                EVENT_OBJECT_FOCUS,
                HMODULE::default(),
                Some(win_event_proc),
                0,
                0,
                WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS,
            );

            // Standard Win32 message loop: DispatchMessageW delivers WINEVENT_OUTOFCONTEXT callbacks cleanly.
            // Check `.0 > 0` (NOT `.as_bool()`) so a `-1` error return exits cleanly instead of spinning forever!
            let mut msg = MSG::default();
            while GetMessageW(&mut msg, HWND::default(), 0, 0).0 > 0 {
                let _ = TranslateMessage(&msg);
                let _ = DispatchMessageW(&msg);
            }

            if !focus_event_hook.is_invalid() {
                let _ = UnhookWinEvent(focus_event_hook);
            }
            if !fg_event_hook.is_invalid() {
                let _ = UnhookWinEvent(fg_event_hook);
            }
            if let Some(mh) = mouse_hook {
                let _ = UnhookWindowsHookEx(mh);
            }
            let _ = UnhookWindowsHookEx(kb_hook);
            HOOK_THREAD_ID.store(0, Ordering::SeqCst);
            HOOK_RUNNING.store(false, Ordering::SeqCst);
        })
        .ok();
}

pub fn stop_typing_hook() {
    HOOK_ARMED_HINT.store(false, Ordering::SeqCst);
    SECURITY_BLOCKED.store(false, Ordering::SeqCst);
    {
        let (lock, cvar) = probe_signal();
        if let Ok(mut sig) = lock.lock() {
            sig.stop = true;
            cvar.notify_all();
        }
    }
    {
        let mut st = state().lock().unwrap();
        st.armed = false;
        st.handing_off = false;
        st.handoff_deadline = None;
        st.buffered.clear();
        st.swallowed_vks.clear();
    }
    if let Ok(mut anchors) = anchor_state().lock() {
        anchors.last_click = None;
        anchors.cached_uia = None;
    }
    let tid = HOOK_THREAD_ID.load(Ordering::SeqCst);
    if tid != 0 {
        unsafe {
            let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
        }
    }
}

pub fn set_typing_hook_armed(armed: bool) {
    HOOK_ARMED_HINT.store(armed, Ordering::SeqCst);
    {
        let mut st = state().lock().unwrap();
        st.armed = armed;
        if !armed && !st.handing_off {
            st.buffered.clear();
            st.swallowed_vks.clear();
        }
    }
    if armed {
        // Optimistically clear stale block and run one async security/anchor probe for the current foreground window
        SECURITY_BLOCKED.store(false, Ordering::Release);
        signal_security_probe();
    }
}

pub fn cancel_typing_handoff() {
    let mut st = state().lock().unwrap();
    st.handing_off = false;
    st.handoff_deadline = None;
    st.buffered.clear();
    st.swallowed_vks.clear();
}

pub fn flush_and_replay_buffered_keys(expected_hwnd: isize) {
    let keys = {
        let mut st = state().lock().unwrap();
        let taken = std::mem::take(&mut st.buffered);
        st.handing_off = false;
        st.handoff_deadline = None;
        st.armed = false;
        taken
    };

    if keys.is_empty() {
        return;
    }

    thread::spawn(move || {
        // Ensure our staging window actually owns Windows foreground focus before replaying buffered keystrokes
        // so letters NEVER leak back into the underlying app if activation takes a few extra ms!
        if expected_hwnd != 0 {
            for _ in 0..8 {
                let fg = unsafe { GetForegroundWindow().0 as isize };
                if fg == expected_hwnd {
                    break;
                }
                bring_window_to_front(expected_hwnd);
                thread::sleep(Duration::from_millis(12));
            }
            if unsafe { GetForegroundWindow().0 as isize } != expected_hwnd {
                return;
            }
        }
        thread::sleep(Duration::from_millis(12));
        for item in keys {
            send_replay_key(item.vk, item.shift);
        }
    });
}

pub fn capture_previous_window() {
    unsafe {
        let fg = GetForegroundWindow();
        if !fg.0.is_null() && !is_own_window(fg) {
            PREVIOUS_HWND.store(fg.0 as isize, Ordering::SeqCst);
        }
    }
}

pub fn restore_previous_window() {
    let raw = PREVIOUS_HWND.load(Ordering::SeqCst);
    if raw != 0 {
        bring_window_to_front(raw);
    }
}

/// Reliably activates `raw_hwnd` to the foreground even when called from a background/WH_KEYBOARD_LL context
/// by temporarily attaching thread input to the current foreground window's thread.
pub fn bring_window_to_front(raw_hwnd: isize) {
    if raw_hwnd == 0 {
        return;
    }
    unsafe {
        let target = HWND(raw_hwnd as *mut _);
        let fg = GetForegroundWindow();
        let cur_tid = GetCurrentThreadId();
        let fg_tid = if !fg.0.is_null() {
            GetWindowThreadProcessId(fg, None)
        } else {
            0
        };
        let target_tid = GetWindowThreadProcessId(target, None);

        let attached_fg =
            fg_tid != 0 && fg_tid != cur_tid && AttachThreadInput(cur_tid, fg_tid, true).as_bool();
        let attached_target = target_tid != 0
            && target_tid != cur_tid
            && target_tid != fg_tid
            && AttachThreadInput(cur_tid, target_tid, true).as_bool();

        let _ = BringWindowToTop(target);
        let _ = SetForegroundWindow(target);

        if attached_target {
            let _ = AttachThreadInput(cur_tid, target_tid, false);
        }
        if attached_fg {
            let _ = AttachThreadInput(cur_tid, fg_tid, false);
        }
    }
}

/// Resolves the best screen anchor in physical pixels without blocking the hook thread:
/// 1. Exact Win32 caret (`GetGUIThreadInfo`)
/// 2. Fresh small UIA input bounding box (when fresher than the last mouse click)
/// 3. Exact recent left-click coordinates inside the same foreground window (follows Google Search / WeChat / custom apps!)
/// 4. Cached UIA input box -> split chat composer area -> current mouse cursor
pub fn locate_active_anchor() -> Option<AnchorRect> {
    unsafe {
        let fg = GetForegroundWindow();
        if !fg.0.is_null() && !is_own_window(fg) {
            let fg_raw = fg.0 as isize;
            let mut pid = 0u32;
            let tid = GetWindowThreadProcessId(fg, Some(&mut pid as *mut u32));
            let mut gui = GUITHREADINFO {
                cbSize: size_of::<GUITHREADINFO>() as u32,
                ..Default::default()
            };

            // 1. Exact caret coordinates inside focused text control (physical pixels)
            if GetGUIThreadInfo(tid, &mut gui).is_ok() && !gui.hwndCaret.0.is_null() {
                let mut pt = POINT {
                    x: gui.rcCaret.left,
                    y: gui.rcCaret.top,
                };
                if ClientToScreen(gui.hwndCaret, &mut pt).as_bool() {
                    let h = (gui.rcCaret.bottom - gui.rcCaret.top).clamp(14, 48);
                    let w = (gui.rcCaret.right - gui.rcCaret.left).max(2);
                    return Some(AnchorRect {
                        x: pt.x,
                        y: pt.y,
                        width: w,
                        height: h,
                    });
                }
            }

            // 2 & 3. Fresh UIA input box vs exact recent left-click in the same foreground window
            if let Ok(anchors) = anchor_state().try_lock() {
                let now = Instant::now();
                let matching_uia = anchors.cached_uia.filter(|u| u.hwnd == fg_raw);
                let matching_click = anchors.last_click.filter(|c| {
                    c.hwnd == fg_raw && now.duration_since(c.timestamp) < Duration::from_secs(120)
                });

                if let Some(uia) = matching_uia {
                    let uia_is_fresher = match matching_click {
                        Some(click) => uia.timestamp >= click.timestamp,
                        None => true,
                    };
                    if uia_is_fresher {
                        return Some(uia.rect);
                    }
                }

                if let Some(click) = matching_click {
                    return Some(AnchorRect {
                        x: click.x - 20,
                        y: click.y - 12,
                        width: 40,
                        height: 24,
                    });
                }

                if let Some(uia) = matching_uia {
                    return Some(uia.rect);
                }
            }

            // 4. Fallback to chat window bottom-right composer area (for known split-pane chat apps when no click recorded)
            let mut rect = RECT::default();
            if GetWindowRect(fg, &mut rect).is_ok() {
                let width = (rect.right - rect.left).max(200);
                if width > 640 && is_split_chat_exe(pid) {
                    let sidebar = (width as f32 * 0.32).min(300.0) as i32;
                    let pane_x = rect.left + sidebar;
                    let pane_w = width - sidebar;
                    return Some(AnchorRect {
                        x: pane_x + (pane_w - 480).max(0) / 2,
                        y: rect.bottom - 145,
                        width: 480.min(pane_w),
                        height: 36,
                    });
                }
            }
        }

        // 5. Mouse cursor fallback (physical pixels)
        let mut cursor = POINT::default();
        if GetCursorPos(&mut cursor).is_ok() {
            return Some(AnchorRect {
                x: cursor.x - 20,
                y: cursor.y - 12,
                width: 40,
                height: 24,
            });
        }
    }
    None
}

pub fn set_clipboard_text(text: &str) -> Result<(), String> {
    let _guard = clipboard_lock()
        .lock()
        .map_err(|_| "剪贴板锁异常".to_string())?;
    let mut cb = arboard::Clipboard::new().map_err(|e| e.to_string())?;
    cb.set_text(text.to_string()).map_err(|e| e.to_string())
}

pub fn read_selected_text() -> Option<String> {
    let _guard = clipboard_lock().lock().ok()?;
    let mut cb = arboard::Clipboard::new().ok()?;
    let prev = cb.get_text().ok();

    let _ = cb.clear();
    // Release Alt/Shift/Win modifiers held from the global shortcut (e.g. Alt+D) so target receives pure Ctrl+C!
    release_interfering_modifiers(false);
    send_key_combo(b'C' as u16, true, false);

    let mut copied = None;
    for _ in 0..8 {
        thread::sleep(Duration::from_millis(20));
        if let Ok(text) = cb.get_text() {
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                copied = Some(trimmed.to_string());
                break;
            }
        }
    }

    if let Some(old) = prev {
        let _ = cb.set_text(old);
    } else {
        let _ = cb.clear();
    }

    copied
}

pub fn inject_text(text: &str, auto_send: bool, auto_send_ctrl_enter: bool) -> InjectResult {
    let prev_clipboard = {
        let _guard = clipboard_lock().lock().ok();
        match arboard::Clipboard::new() {
            Ok(mut cb) => {
                let prev = cb.get_text().ok();
                if cb.set_text(text.to_string()).is_err() {
                    return InjectResult {
                        pasted: false,
                        copied_only: false,
                        message: Some("无法写入系统剪贴板".into()),
                    };
                }
                prev
            }
            Err(_) => {
                return InjectResult {
                    pasted: false,
                    copied_only: false,
                    message: Some("无法访问系统剪贴板".into()),
                };
            }
        }
    };

    restore_previous_window();
    thread::sleep(Duration::from_millis(85));

    release_interfering_modifiers(false);
    send_key_combo(b'V' as u16, true, false);

    if auto_send {
        thread::sleep(Duration::from_millis(85));
        release_interfering_modifiers(auto_send_ctrl_enter);
        send_key_combo(VK_RETURN.0, auto_send_ctrl_enter, false);
    }

    // Restore previous clipboard asynchronously so target app finishes reading Ctrl+V
    let injected_text = text.to_string();
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(380));
        if let Ok(_guard) = clipboard_lock().lock() {
            if let Ok(mut cb) = arboard::Clipboard::new() {
                if cb.get_text().ok().as_deref() == Some(injected_text.as_str()) {
                    if let Some(old) = prev_clipboard {
                        let _ = cb.set_text(old);
                    } else {
                        let _ = cb.clear();
                    }
                }
            }
        }
    });

    InjectResult {
        pasted: true,
        copied_only: false,
        message: None,
    }
}

// MARK: - Event-driven WinEvent / Mouse / Keyboard hooks (strictly non-blocking < 0.01ms)

unsafe extern "system" fn win_event_proc(
    _hook: HWINEVENTHOOK,
    event: u32,
    _hwnd: HWND,
    _id_object: i32,
    _id_child: i32,
    _event_thread: u32,
    _event_time: u32,
) {
    if !HOOK_ARMED_HINT.load(Ordering::Relaxed) {
        return;
    }
    if event == EVENT_SYSTEM_FOREGROUND {
        if let Ok(mut anchors) = anchor_state().try_lock() {
            anchors.cached_uia = None;
        }
        SECURITY_BLOCKED.store(false, Ordering::Release);
    }
    signal_security_probe();
}

unsafe extern "system" fn ll_mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code < 0 {
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    let msg = wparam.0 as u32;
    if msg != WM_LBUTTONDOWN && msg != WM_LBUTTONUP {
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    let ms = &*(lparam.0 as *const MSLLHOOKSTRUCT);
    if msg == WM_LBUTTONDOWN {
        MOUSE_DOWN_X.store(ms.pt.x, Ordering::Relaxed);
        MOUSE_DOWN_Y.store(ms.pt.y, Ordering::Relaxed);
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    // WM_LBUTTONUP: record normal click position (ignore drags > 12px) so staging bar follows clicked inputs anywhere
    if HOOK_ARMED_HINT.load(Ordering::Relaxed) {
        let dx = (ms.pt.x - MOUSE_DOWN_X.load(Ordering::Relaxed)) as i64;
        let dy = (ms.pt.y - MOUSE_DOWN_Y.load(Ordering::Relaxed)) as i64;
        if dx * dx + dy * dy <= 144 {
            let fg = GetForegroundWindow();
            if !fg.0.is_null() && !is_own_window(fg) {
                if let Ok(mut anchors) = anchor_state().try_lock() {
                    anchors.last_click = Some(ClickAnchor {
                        hwnd: fg.0 as isize,
                        x: ms.pt.x,
                        y: ms.pt.y,
                        timestamp: Instant::now(),
                    });
                    // Clear stale UIA anchor so clicking a new box immediately follows the new click!
                    anchors.cached_uia = None;
                }
            }
        }
        SECURITY_BLOCKED.store(false, Ordering::Release);
        signal_security_probe();
    }

    CallNextHookEx(HHOOK::default(), code, wparam, lparam)
}

unsafe extern "system" fn ll_keyboard_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code < 0 {
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    let kb = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
    if kb.dwExtraInfo == SYNTHETIC_EVENT_TAG {
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    let msg = wparam.0 as u32;
    let vk = kb.vkCode as u16;

    if msg == WM_KEYUP || msg == WM_SYSKEYUP {
        let was_swallowed = {
            let mut st = state().lock().unwrap();
            st.swallowed_vks.remove(&vk)
        };
        if was_swallowed {
            return LRESULT(1);
        }
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    if msg != WM_KEYDOWN && msg != WM_SYSKEYDOWN {
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    // Never intercept Ctrl / Alt / Win shortcuts; refresh anchor/security probe on Ctrl+L/K/F focus jumps
    let ctrl = GetAsyncKeyState(VK_CONTROL.0 as i32) < 0;
    let alt = GetAsyncKeyState(VK_MENU.0 as i32) < 0;
    let win = GetAsyncKeyState(VK_LWIN.0 as i32) < 0 || GetAsyncKeyState(VK_RWIN.0 as i32) < 0;
    if ctrl || alt || win {
        if ctrl
            && !alt
            && !win
            && matches!(vk, 0x4C | 0x4B | 0x46)
            && HOOK_ARMED_HINT.load(Ordering::Relaxed)
        {
            signal_security_probe();
        }
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    if vk == VK_ESCAPE.0 {
        {
            let mut st = state().lock().unwrap();
            if st.handing_off {
                st.handing_off = false;
                st.handoff_deadline = None;
                st.buffered.clear();
                st.swallowed_vks.clear();
            }
        }
        if HOOK_ARMED_HINT.load(Ordering::Relaxed) {
            signal_security_probe();
        }
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    if vk == VK_TAB.0 {
        if HOOK_ARMED_HINT.load(Ordering::Relaxed) {
            signal_security_probe();
        }
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    let shift = GetAsyncKeyState(VK_SHIFT.0 as i32) < 0;
    let now = Instant::now();

    let mut trigger_callback: Option<TypingCallback> = None;
    let mut should_swallow = false;

    // Fast lock-free deny-only check: armed universally for all external apps except password/security fields!
    let security_blocked = SECURITY_BLOCKED.load(Ordering::Acquire);

    {
        let mut st = state().lock().unwrap();
        if st.handing_off {
            if st.handoff_deadline.map_or(true, |d| now > d) {
                st.handing_off = false;
                st.handoff_deadline = None;
                st.buffered.clear();
                st.swallowed_vks.clear();
            } else if is_continuation_vk(vk) && st.buffered.len() < 24 {
                st.buffered.push(BufferedKey { vk, shift });
                st.swallowed_vks.insert(vk);
                should_swallow = true;
            }
        }

        if !should_swallow && !st.handing_off && st.armed && !security_blocked && is_letter_vk(vk) {
            // Fast synchronous own-window guard (< 0.002ms) so typing in our own window is never intercepted
            let fg = GetForegroundWindow();
            if !fg.0.is_null() && !is_own_window(fg) {
                st.handing_off = true;
                st.handoff_deadline = Some(now + Duration::from_millis(750));
                st.buffered.clear();
                st.buffered.push(BufferedKey { vk, shift });
                st.swallowed_vks.insert(vk);
                trigger_callback = st.callback.clone();
                should_swallow = true;
            }
        }
    }

    if let Some(cb) = trigger_callback {
        capture_previous_window();
        let anchor = locate_active_anchor();
        thread::spawn(move || cb(anchor));
    }

    if should_swallow {
        return LRESULT(1);
    }

    CallNextHookEx(HHOOK::default(), code, wparam, lparam)
}

#[inline]
fn is_letter_vk(vk: u16) -> bool {
    (0x41..=0x5A).contains(&vk)
}

#[inline]
fn is_continuation_vk(vk: u16) -> bool {
    is_letter_vk(vk)
        || (0x30..=0x39).contains(&vk)
        || vk == VK_SPACE.0
        || vk == VK_BACK.0
        || vk == VK_OEM_COMMA.0
        || vk == VK_OEM_PERIOD.0
        || vk == VK_OEM_1.0
        || vk == VK_OEM_2.0
        || vk == VK_OEM_4.0
        || vk == VK_OEM_6.0
        || vk == VK_OEM_7.0
        || vk == VK_OEM_MINUS.0
        || vk == VK_OEM_PLUS.0
}

unsafe fn is_own_window(hwnd: HWND) -> bool {
    let mut pid = 0u32;
    GetWindowThreadProcessId(hwnd, Some(&mut pid as *mut u32));
    pid == GetCurrentProcessId()
}

/// Event-driven background probe: ONLY blocks ChatTrans itself, security/password processes, and password inputs
/// (`CurrentIsPassword` / `ES_PASSWORD`), while optionally caching a small UIA input box rect for anchor positioning.
unsafe fn probe_security_and_anchor_off_hook(automation: Option<&IUIAutomation>) {
    let fg = GetForegroundWindow();
    if fg.0.is_null() || is_own_window(fg) {
        SECURITY_BLOCKED.store(true, Ordering::Release);
        return;
    }

    let mut pid = 0u32;
    let tid = GetWindowThreadProcessId(fg, Some(&mut pid as *mut u32));

    if is_security_process_exe(pid) {
        SECURITY_BLOCKED.store(true, Ordering::Release);
        return;
    }

    let mut is_password = false;
    let mut uia_small_box: Option<AnchorRect> = None;

    // 1. Check UIA focused element for password flag + optional small input box bounds
    if let Some(uia) = automation {
        if let Ok(elem) = uia.GetFocusedElement() {
            let elem_pid = elem.CurrentProcessId().ok().map(|p| p as u32);
            if elem_pid == Some(GetCurrentProcessId()) {
                SECURITY_BLOCKED.store(true, Ordering::Release);
                return;
            }
            if elem
                .CurrentIsPassword()
                .map(|b| b.as_bool())
                .unwrap_or(false)
            {
                is_password = true;
            } else if elem_pid == Some(pid) {
                if let Ok(r) = elem.CurrentBoundingRectangle() {
                    let w = r.right - r.left;
                    let h = r.bottom - r.top;
                    // Only treat genuinely input-sized boxes as UIA anchors (never whole webpages or windows!)
                    if (24..=1100).contains(&w) && (12..=260).contains(&h) {
                        uia_small_box = Some(AnchorRect {
                            x: r.left,
                            y: r.top,
                            width: w,
                            height: h,
                        });
                    }
                }
            }
        }
    }

    // 2. Classic Win32 Edit/RichEdit password check (covers native Win32 dialogs where UIA may not report IsPassword)
    if !is_password {
        let mut gui = GUITHREADINFO {
            cbSize: size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        if GetGUIThreadInfo(tid, &mut gui).is_ok() {
            let focus = if !gui.hwndFocus.0.is_null() {
                gui.hwndFocus
            } else {
                fg
            };
            let cls = window_class_name(focus).to_ascii_lowercase();
            if cls.contains("edit") || cls.contains("richedit") {
                let style = GetWindowLongW(focus, GWL_STYLE);
                if (style & ES_PASSWORD) != 0 {
                    is_password = true;
                } else {
                    let mut pw_char = 0usize;
                    if SendMessageTimeoutW(
                        focus,
                        EM_GETPASSWORDCHAR,
                        WPARAM(0),
                        LPARAM(0),
                        SMTO_ABORTIFHUNG,
                        40,
                        Some(&mut pw_char as *mut usize),
                    )
                    .0 != 0
                        && pw_char != 0
                    {
                        is_password = true;
                    }
                }
            }
        }
    }

    SECURITY_BLOCKED.store(is_password, Ordering::Release);

    if let Ok(mut anchors) = anchor_state().lock() {
        if is_password {
            anchors.cached_uia = None;
        } else if let Some(rect) = uia_small_box {
            anchors.cached_uia = Some(CachedUiaAnchor {
                hwnd: fg.0 as isize,
                rect,
                timestamp: Instant::now(),
            });
        }
    }
}

unsafe fn window_class_name(hwnd: HWND) -> String {
    let mut buf = [0u16; 128];
    let len = GetClassNameW(hwnd, &mut buf) as usize;
    String::from_utf16_lossy(&buf[..len])
}

unsafe fn query_process_exe_lower(pid: u32) -> Option<String> {
    let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
        return None;
    };
    let mut buf = [0u16; 260];
    let mut size = buf.len() as u32;
    let ok = QueryFullProcessImageNameW(
        handle,
        PROCESS_NAME_WIN32,
        windows::core::PWSTR(buf.as_mut_ptr()),
        &mut size,
    )
    .is_ok();
    let _ = CloseHandle(handle);
    if !ok {
        return None;
    }
    Some(String::from_utf16_lossy(&buf[..size as usize]).to_ascii_lowercase())
}

unsafe fn is_security_process_exe(pid: u32) -> bool {
    let Some(path) = query_process_exe_lower(pid) else {
        return false;
    };
    [
        "1password.exe",
        "bitwarden.exe",
        "keepass.exe",
        "keepassxc.exe",
        "lastpass.exe",
        "credentialuibroker.exe",
        "consent.exe",
        "logonui.exe",
        "lockapp.exe",
    ]
    .iter()
    .any(|name| path.ends_with(name))
}

unsafe fn is_split_chat_exe(pid: u32) -> bool {
    let Some(path) = query_process_exe_lower(pid) else {
        return false;
    };
    [
        "wechat.exe",
        "weixin.exe",
        "qq.exe",
        "wxwork.exe",
        "slack.exe",
        "discord.exe",
        "telegram.exe",
        "feishu.exe",
        "dingtalk.exe",
        "ms-teams.exe",
        "teams.exe",
    ]
    .iter()
    .any(|name| path.ends_with(name))
}

/// Releases physically depressed interfering modifiers (e.g. Alt from `Alt+D` or Ctrl from `Ctrl+Enter`)
/// so synthetic `Ctrl+C` / `Ctrl+V` / `Return` are never mangled into `Ctrl+Alt+C` or `Ctrl+Return`.
fn release_interfering_modifiers(keep_ctrl: bool) {
    let mut ups: Vec<INPUT> = Vec::with_capacity(8);
    let candidates: &[u16] = if keep_ctrl {
        &[
            VK_MENU.0,
            VK_LMENU.0,
            VK_RMENU.0,
            VK_SHIFT.0,
            VK_LSHIFT.0,
            VK_RSHIFT.0,
            VK_LWIN.0,
            VK_RWIN.0,
        ]
    } else {
        &[
            VK_MENU.0,
            VK_LMENU.0,
            VK_RMENU.0,
            VK_SHIFT.0,
            VK_LSHIFT.0,
            VK_RSHIFT.0,
            VK_LWIN.0,
            VK_RWIN.0,
            VK_CONTROL.0,
            VK_LCONTROL.0,
            VK_RCONTROL.0,
        ]
    };

    unsafe {
        for &vk in candidates {
            if GetAsyncKeyState(vk as i32) < 0 {
                ups.push(make_key_input(vk, true));
            }
        }
        if !ups.is_empty() {
            let _ = SendInput(&ups, size_of::<INPUT>() as i32);
            thread::sleep(Duration::from_millis(12));
        }
    }
}

fn send_replay_key(vk: u16, shift: bool) {
    let physical_shift_down = unsafe { GetAsyncKeyState(VK_SHIFT.0 as i32) < 0 };
    let mut inputs: Vec<INPUT> = Vec::with_capacity(4);
    if shift && !physical_shift_down {
        inputs.push(make_key_input(VK_SHIFT.0, false));
    }
    inputs.push(make_key_input(vk, false));
    inputs.push(make_key_input(vk, true));
    if shift && !physical_shift_down {
        inputs.push(make_key_input(VK_SHIFT.0, true));
    }
    unsafe {
        let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
    }
}

fn send_key_combo(vk: u16, ctrl: bool, shift: bool) {
    let mut inputs: Vec<INPUT> = Vec::with_capacity(6);
    if ctrl {
        inputs.push(make_key_input(VK_CONTROL.0, false));
    }
    if shift {
        inputs.push(make_key_input(VK_SHIFT.0, false));
    }
    inputs.push(make_key_input(vk, false));
    inputs.push(make_key_input(vk, true));
    if shift {
        inputs.push(make_key_input(VK_SHIFT.0, true));
    }
    if ctrl {
        inputs.push(make_key_input(VK_CONTROL.0, true));
    }

    unsafe {
        let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
    }
}

fn make_key_input(vk: u16, key_up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(vk),
                wScan: 0,
                dwFlags: if key_up {
                    KEYEVENTF_KEYUP
                } else {
                    Default::default()
                },
                time: 0,
                dwExtraInfo: SYNTHETIC_EVENT_TAG,
            },
        },
    }
}
