use std::collections::HashSet;
use std::mem::size_of;
use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicU32, Ordering};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{CloseHandle, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::ClientToScreen;
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
};
use windows::Win32::System::Threading::{
    AttachThreadInput, GetCurrentProcessId, GetCurrentThreadId, OpenProcess,
    QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationTextEditPattern, IUIAutomationValuePattern,
    UIA_ComboBoxControlTypeId, UIA_CustomControlTypeId, UIA_DocumentControlTypeId,
    UIA_EditControlTypeId, UIA_PaneControlTypeId, UIA_TextEditPatternId, UIA_ValuePatternId,
    UIA_WindowControlTypeId,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP,
    VIRTUAL_KEY, VK_BACK, VK_CONTROL, VK_ESCAPE, VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN,
    VK_MENU, VK_OEM_1, VK_OEM_2, VK_OEM_4, VK_OEM_6, VK_OEM_7, VK_OEM_COMMA, VK_OEM_MINUS,
    VK_OEM_PERIOD, VK_OEM_PLUS, VK_RCONTROL, VK_RETURN, VK_RMENU, VK_RSHIFT, VK_RWIN, VK_SHIFT,
    VK_SPACE,
};
use windows::Win32::UI::WindowsAndMessaging::{
    BringWindowToTop, CallNextHookEx, GetClassNameW, GetCursorPos, GetForegroundWindow,
    GetGUIThreadInfo, GetMessageW, GetWindowLongW, GetWindowRect, GetWindowThreadProcessId,
    PostThreadMessageW, SendMessageTimeoutW, SetForegroundWindow, SetWindowsHookExW,
    UnhookWindowsHookEx, GUITHREADINFO, GWL_STYLE, HHOOK, KBDLLHOOKSTRUCT, MSG, SMTO_ABORTIFHUNG,
    WH_KEYBOARD_LL, WM_KEYDOWN, WM_KEYUP, WM_QUIT, WM_SYSKEYDOWN, WM_SYSKEYUP,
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
static HOOK_RUNNING: AtomicBool = AtomicBool::new(false);
static HOOK_ARMED_HINT: AtomicBool = AtomicBool::new(false);
static EXTERNAL_EDITABLE_FOCUSED: AtomicBool = AtomicBool::new(false);
static FOCUS_WATCHER_STOP: AtomicBool = AtomicBool::new(false);
static HOOK_THREAD_ID: AtomicU32 = AtomicU32::new(0);
static PREVIOUS_HWND: AtomicIsize = AtomicIsize::new(0);
static CLIPBOARD_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn state() -> &'static Mutex<HookState> {
    HOOK_STATE.get_or_init(|| Mutex::new(HookState::default()))
}

fn clipboard_lock() -> &'static Mutex<()> {
    CLIPBOARD_LOCK.get_or_init(|| Mutex::new(()))
}

pub fn capabilities() -> PlatformCapabilities {
    PlatformCapabilities {
        os: "windows".to_string(),
        session: "win32".to_string(),
        supports_typing_autopopup: true,
        supports_auto_paste: true,
        note: "Windows 原生支持低级键盘钩子（打字即弹）、UI Automation 密码框防护、光标定位及无痕粘贴自动发送，完整兼容微软拼音/搜狗/微信/小狼毫输入法。".to_string(),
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

    FOCUS_WATCHER_STOP.store(false, Ordering::SeqCst);
    EXTERNAL_EDITABLE_FOCUSED.store(false, Ordering::SeqCst);

    // 1. Background UI Automation focus watcher (keeps WH_KEYBOARD_LL strictly <0.01ms with zero blocking calls!)
    thread::Builder::new()
        .name("chattrans-win-uia-focus".into())
        .spawn(|| unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let automation: Option<IUIAutomation> =
                CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok();

            while !FOCUS_WATCHER_STOP.load(Ordering::Relaxed) {
                if HOOK_ARMED_HINT.load(Ordering::Relaxed) {
                    let editable = inspect_external_editable_off_hook(automation.as_ref());
                    EXTERNAL_EDITABLE_FOCUSED.store(editable, Ordering::Release);
                    thread::sleep(Duration::from_millis(120));
                } else {
                    EXTERNAL_EDITABLE_FOCUSED.store(false, Ordering::Release);
                    thread::sleep(Duration::from_millis(240));
                }
            }

            EXTERNAL_EDITABLE_FOCUSED.store(false, Ordering::Release);
            drop(automation);
            CoUninitialize();
        })
        .ok();

    // 2. Low-level keyboard hook thread
    thread::Builder::new()
        .name("chattrans-win-hook".into())
        .spawn(|| unsafe {
            let tid = GetCurrentThreadId();
            HOOK_THREAD_ID.store(tid, Ordering::SeqCst);

            let hook: HHOOK = match SetWindowsHookExW(
                WH_KEYBOARD_LL,
                Some(ll_keyboard_proc),
                HINSTANCE::default(),
                0,
            ) {
                Ok(h) => h,
                Err(_) => {
                    FOCUS_WATCHER_STOP.store(true, Ordering::SeqCst);
                    HOOK_RUNNING.store(false, Ordering::SeqCst);
                    HOOK_THREAD_ID.store(0, Ordering::SeqCst);
                    return;
                }
            };

            // Check `.0 > 0` (NOT `.as_bool()`) so a `-1` error return exits cleanly instead of spinning forever!
            let mut msg = MSG::default();
            while GetMessageW(&mut msg, HWND::default(), 0, 0).0 > 0 {}

            let _ = UnhookWindowsHookEx(hook);
            HOOK_THREAD_ID.store(0, Ordering::SeqCst);
            HOOK_RUNNING.store(false, Ordering::SeqCst);
        })
        .ok();
}

pub fn stop_typing_hook() {
    FOCUS_WATCHER_STOP.store(true, Ordering::SeqCst);
    HOOK_ARMED_HINT.store(false, Ordering::SeqCst);
    EXTERNAL_EDITABLE_FOCUSED.store(false, Ordering::SeqCst);
    {
        let mut st = state().lock().unwrap();
        st.armed = false;
        st.handing_off = false;
        st.handoff_deadline = None;
        st.buffered.clear();
        st.swallowed_vks.clear();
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
    let mut st = state().lock().unwrap();
    st.armed = armed;
    if !armed && !st.handing_off {
        st.buffered.clear();
        st.swallowed_vks.clear();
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

    // Verify our staging window actually owns foreground focus before replaying so keys never leak back to the chat box!
    if expected_hwnd != 0 {
        unsafe {
            let fg = GetForegroundWindow();
            if fg.0 as isize != expected_hwnd {
                bring_window_to_front(expected_hwnd);
                thread::sleep(Duration::from_millis(16));
                if GetForegroundWindow().0 as isize != expected_hwnd {
                    return;
                }
            }
        }
    }

    for k in keys {
        send_replay_key(k.vk, k.shift);
    }
}

pub fn capture_previous_window() {
    unsafe {
        let hwnd = GetForegroundWindow();
        if !hwnd.0.is_null() && !is_own_window(hwnd) {
            PREVIOUS_HWND.store(hwnd.0 as isize, Ordering::SeqCst);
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

        let attached_fg = fg_tid != 0 && fg_tid != cur_tid && AttachThreadInput(cur_tid, fg_tid, true).as_bool();
        let attached_target =
            target_tid != 0 && target_tid != cur_tid && target_tid != fg_tid && AttachThreadInput(cur_tid, target_tid, true).as_bool();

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

pub fn locate_active_anchor() -> Option<AnchorRect> {
    unsafe {
        let fg = GetForegroundWindow();
        if !fg.0.is_null() && !is_own_window(fg) {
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

            // 2. Fallback to chat window bottom-right composer area (physical pixels)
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
                return Some(AnchorRect {
                    x: rect.left + (width - 460).max(0) / 2,
                    y: rect.bottom - 110,
                    width: 460.min(width),
                    height: 36,
                });
            }
        }

        // 3. Mouse cursor fallback (physical pixels)
        let mut cursor = POINT::default();
        if GetCursorPos(&mut cursor).is_ok() {
            return Some(AnchorRect {
                x: cursor.x - 20,
                y: cursor.y - 10,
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
                }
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

// MARK: - Low-level keyboard hook (strictly non-blocking < 0.01ms) & Win32 UIA focus inspection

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

    // Never intercept Ctrl / Alt / Win shortcuts
    let ctrl = GetAsyncKeyState(VK_CONTROL.0 as i32) < 0;
    let alt = GetAsyncKeyState(VK_MENU.0 as i32) < 0;
    let win = GetAsyncKeyState(VK_LWIN.0 as i32) < 0 || GetAsyncKeyState(VK_RWIN.0 as i32) < 0;
    if ctrl || alt || win {
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    if vk == VK_ESCAPE.0 {
        let mut st = state().lock().unwrap();
        if st.handing_off {
            st.handing_off = false;
            st.handoff_deadline = None;
            st.buffered.clear();
            st.swallowed_vks.clear();
        }
        return CallNextHookEx(HHOOK::default(), code, wparam, lparam);
    }

    let shift = GetAsyncKeyState(VK_SHIFT.0 as i32) < 0;
    let now = Instant::now();

    let mut trigger_callback: Option<TypingCallback> = None;
    let mut should_swallow = false;

    // Fast lock-free check computed asynchronously by the background UIA focus watcher!
    let external_editable = EXTERNAL_EDITABLE_FOCUSED.load(Ordering::Acquire);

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

        if !should_swallow
            && !st.handing_off
            && st.armed
            && external_editable
            && is_letter_vk(vk)
        {
            st.handing_off = true;
            st.handoff_deadline = Some(now + Duration::from_millis(750));
            st.buffered.clear();
            st.buffered.push(BufferedKey { vk, shift });
            st.swallowed_vks.insert(vk);
            trigger_callback = st.callback.clone();
            should_swallow = true;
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

/// Runs off the hook thread using Windows UI Automation (to block browser/Electron password boxes and non-editable web pages)
/// with a strict Win32 Edit-class fallback.
unsafe fn inspect_external_editable_off_hook(automation: Option<&IUIAutomation>) -> bool {
    let fg = GetForegroundWindow();
    if fg.0.is_null() || is_own_window(fg) {
        return false;
    }

    let mut pid = 0u32;
    let tid = GetWindowThreadProcessId(fg, Some(&mut pid as *mut u32));
    let is_split_chat = is_split_chat_exe(pid);

    // 1. Primary path: Windows UI Automation (handles Chrome, Edge, Firefox, Electron, UWP, Win32)
    if let Some(uia) = automation {
        if let Ok(elem) = uia.GetFocusedElement() {
            if elem.CurrentProcessId().ok().map(|p| p as u32) == Some(GetCurrentProcessId()) {
                return false;
            }
            // NEVER intercept password inputs in ANY browser, Electron, or native app!
            if elem.CurrentIsPassword().map(|b| b.as_bool()).unwrap_or(false) {
                return false;
            }
            if !elem.CurrentIsEnabled().map(|b| b.as_bool()).unwrap_or(true) {
                return false;
            }

            if let Ok(ctrl_type) = elem.CurrentControlType() {
                if ctrl_type == UIA_EditControlTypeId || ctrl_type == UIA_ComboBoxControlTypeId {
                    if let Ok(val_pat) =
                        elem.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                    {
                        if val_pat
                            .CurrentIsReadOnly()
                            .map(|b| b.as_bool())
                            .unwrap_or(false)
                        {
                            return false;
                        }
                    }
                    return true;
                }

                if ctrl_type == UIA_DocumentControlTypeId {
                    if let Ok(val_pat) =
                        elem.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                    {
                        return !val_pat
                            .CurrentIsReadOnly()
                            .map(|b| b.as_bool())
                            .unwrap_or(true);
                    }
                    if elem
                        .GetCurrentPatternAs::<IUIAutomationTextEditPattern>(UIA_TextEditPatternId)
                        .is_ok()
                    {
                        return true;
                    }
                    // Read-only browser web pages have Document control type without editable patterns
                    return false;
                }

                // Custom Qt/canvas chat apps (e.g. WeChat/QQ) sometimes expose only Pane/Custom/Window
                if is_split_chat
                    && (ctrl_type == UIA_CustomControlTypeId
                        || ctrl_type == UIA_PaneControlTypeId
                        || ctrl_type == UIA_WindowControlTypeId)
                {
                    return true;
                }

                // Buttons, links, tabs, lists, scrollbars, video players -> never intercept!
                return false;
            }
        }
    }

    // 2. Fallback: classic Win32 Edit / RichEdit / caret inspection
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
        let is_win32_edit = cls.contains("edit") || cls.contains("richedit");

        // Only check ES_PASSWORD / EM_GETPASSWORDCHAR on actual Win32 Edit/RichEdit controls
        if is_win32_edit {
            let style = GetWindowLongW(focus, GWL_STYLE);
            if (style & ES_PASSWORD) != 0 {
                return false;
            }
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
                return false;
            }
            return true;
        }

        if !gui.hwndCaret.0.is_null() {
            return true;
        }
    }

    is_split_chat
}

unsafe fn window_class_name(hwnd: HWND) -> String {
    let mut buf = [0u16; 128];
    let len = GetClassNameW(hwnd, &mut buf) as usize;
    String::from_utf16_lossy(&buf[..len])
}

unsafe fn is_split_chat_exe(pid: u32) -> bool {
    let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
        return false;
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
        return false;
    }
    let path = String::from_utf16_lossy(&buf[..size as usize]).to_ascii_lowercase();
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
