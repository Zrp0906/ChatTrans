pub mod core;
pub mod platform;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use serde::Serialize;
use tauri::image::Image;
use tauri::menu::{MenuBuilder, MenuItemBuilder};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{
    AppHandle, Emitter, LogicalSize, Manager, PhysicalPosition, Position, Size, State,
    WebviewWindow, WindowEvent,
};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut, ShortcutState};

use crate::core::config::{AppConfig, AutoSendKey, ConfigStore, DeliveryMode, TranslationEngine};
use crate::core::languages::{infer_selection_languages, Language};
use crate::core::service::{TranslationOutput, TranslationService};
use crate::platform::{AnchorRect, InjectResult, PlatformCapabilities};

pub struct AppState {
    pub config_store: Arc<ConfigStore>,
    pub translation_service: Arc<TranslationService>,
    pub staging_visible: AtomicBool,
    pub selection_visible: AtomicBool,
    pub tray_ready: AtomicBool,
    pub pending_staging_open: Mutex<Option<StagingOpenPayload>>,
    pub pending_selection_open: Mutex<Option<SelectionOpenPayload>>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectionOpenPayload {
    text: String,
    source_language: Language,
    target_language: Language,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StagingOpenPayload {
    from_typing_hook: bool,
}

fn raw_hwnd_of(win: &WebviewWindow) -> isize {
    #[cfg(target_os = "windows")]
    {
        win.hwnd().map(|h| h.0 as isize).unwrap_or(0)
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = win;
        0
    }
}

fn bring_main_window_to_front(app: &AppHandle) {
    platform::capture_previous_window();
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.unminimize();
        let _ = w.show();
        let _ = w.set_focus();
        platform::bring_window_to_front(raw_hwnd_of(&w));
    }
    let st = app.state::<AppState>();
    sync_typing_hook_armed(app, &st);
}

/// Positions a floating window using physical coordinates clamped safely inside the anchor's monitor
/// (supporting HiDPI scaling and multi-monitor negative coordinates).
fn position_floating_window(
    win: &WebviewWindow,
    anchor: Option<AnchorRect>,
    logical_width: f64,
    logical_height: f64,
    prefer_above: bool,
) {
    let _ = win.set_size(Size::Logical(LogicalSize::new(
        logical_width,
        logical_height,
    )));

    let Some(a) = anchor else {
        let _ = win.center();
        return;
    };

    let monitors = win.available_monitors().unwrap_or_default();
    let target_monitor = monitors
        .into_iter()
        .find(|m| {
            let p = m.position();
            let s = m.size();
            a.x >= p.x && a.x < p.x + s.width as i32 && a.y >= p.y && a.y < p.y + s.height as i32
        })
        .or_else(|| win.primary_monitor().ok().flatten());

    if let Some(mon) = target_monitor {
        let scale = mon.scale_factor();
        let phys_w = (logical_width * scale).round() as i32;
        let phys_h = (logical_height * scale).round() as i32;
        let gap = (12.0 * scale).round() as i32;
        let margin = (12.0 * scale).round() as i32;

        let mon_pos = mon.position();
        let mon_size = mon.size();
        let min_x = mon_pos.x + margin;
        let max_x = (mon_pos.x + mon_size.width as i32 - phys_w - margin).max(min_x);
        let min_y = mon_pos.y + margin;
        let max_y = (mon_pos.y + mon_size.height as i32 - phys_h - margin).max(min_y);

        let ideal_x = a.x - (16.0 * scale).round() as i32;
        let x = ideal_x.clamp(min_x, max_x);

        let above_y = a.y - phys_h - gap;
        let below_y = a.y + a.height + gap;
        let y = if prefer_above {
            if above_y >= min_y {
                above_y.clamp(min_y, max_y)
            } else {
                below_y.clamp(min_y, max_y)
            }
        } else if below_y <= max_y {
            below_y.clamp(min_y, max_y)
        } else {
            above_y.clamp(min_y, max_y)
        };

        let _ = win.set_position(Position::Physical(PhysicalPosition::new(x, y)));
    } else {
        let _ = win.center();
    }
}

// MARK: - Tauri IPC Commands

#[tauri::command]
fn get_config(state: State<'_, AppState>) -> AppConfig {
    state.config_store.get()
}

#[tauri::command]
fn update_config(
    app: AppHandle,
    state: State<'_, AppState>,
    config: AppConfig,
) -> Result<AppConfig, String> {
    let previous = state.config_store.get();
    let shortcuts_changed = previous.trigger_hotkey != config.trigger_hotkey
        || previous.selection_hotkey != config.selection_hotkey
        || previous.main_window_hotkey != config.main_window_hotkey;

    if shortcuts_changed {
        if let Err(err) = register_hotkeys(&app, &config, true) {
            // Roll back cleanly to previous working shortcuts
            let _ = register_hotkeys(&app, &previous, false);
            return Err(err);
        }
    }

    let (updated, changed) = state.config_store.replace(config);
    if changed {
        sync_typing_hook_armed(&app, &state);
        let _ = app.emit("config-updated", &updated);
    }
    Ok(updated)
}

#[tauri::command]
fn get_capabilities() -> PlatformCapabilities {
    platform::capabilities()
}

#[tauri::command]
async fn translate_text(
    state: State<'_, AppState>,
    text: String,
    source: Language,
    target: Language,
    engine: Option<TranslationEngine>,
    bypass_cache: Option<bool>,
) -> Result<TranslationOutput, String> {
    state
        .translation_service
        .translate(&text, source, target, engine, bypass_cache.unwrap_or(false))
        .await
}

#[tauri::command]
async fn test_connection(
    state: State<'_, AppState>,
    engine: TranslationEngine,
    deepl_api_key: String,
    force_pro_endpoint: bool,
    youdao_app_key: String,
    youdao_app_secret: String,
) -> Result<TranslationOutput, String> {
    match engine {
        TranslationEngine::Deepl => {
            state
                .translation_service
                .test_deepl(&deepl_api_key, force_pro_endpoint)
                .await
        }
        TranslationEngine::Youdao => {
            state
                .translation_service
                .test_youdao(&youdao_app_key, &youdao_app_secret)
                .await
        }
    }
}

#[tauri::command]
fn clear_cache(state: State<'_, AppState>) {
    state.translation_service.clear_cache();
}

#[tauri::command]
fn staging_ready_for_replay(app: AppHandle) {
    let expected_hwnd = app
        .get_webview_window("staging")
        .map(|w| raw_hwnd_of(&w))
        .unwrap_or(0);
    platform::flush_and_replay_buffered_keys(expected_hwnd);
}

#[tauri::command]
fn take_pending_staging_open(state: State<'_, AppState>) -> Option<StagingOpenPayload> {
    state.pending_staging_open.lock().ok()?.take()
}

#[tauri::command]
fn take_pending_selection_open(state: State<'_, AppState>) -> Option<SelectionOpenPayload> {
    state.pending_selection_open.lock().ok()?.take()
}

#[tauri::command]
async fn commit_staging_text(
    app: AppHandle,
    state: State<'_, AppState>,
    text: String,
    force_auto_send: bool,
) -> Result<InjectResult, String> {
    let cfg = state.config_store.get();
    let should_auto_send = force_auto_send || cfg.delivery_mode == DeliveryMode::InsertAndSend;
    let ctrl_enter_send = cfg.auto_send_key == AutoSendKey::CtrlEnter;

    state.staging_visible.store(false, Ordering::SeqCst);
    if let Some(win) = app.get_webview_window("staging") {
        let _ = win.hide();
    }

    let result = tokio::task::spawn_blocking(move || {
        platform::inject_text(&text, should_auto_send, ctrl_enter_send)
    })
    .await
    .map_err(|e| e.to_string())?;

    sync_typing_hook_armed(&app, &state);
    Ok(result)
}

#[tauri::command]
fn dismiss_staging(app: AppHandle, state: State<'_, AppState>, restore_focus: bool) {
    platform::cancel_typing_handoff();
    state.staging_visible.store(false, Ordering::SeqCst);
    if let Some(win) = app.get_webview_window("staging") {
        let _ = win.hide();
    }
    if restore_focus {
        platform::restore_previous_window();
    }
    sync_typing_hook_armed(&app, &state);
}

#[tauri::command]
fn dismiss_selection(app: AppHandle, state: State<'_, AppState>, restore_focus: bool) {
    state.selection_visible.store(false, Ordering::SeqCst);
    if let Some(win) = app.get_webview_window("selection") {
        let _ = win.hide();
    }
    if restore_focus {
        platform::restore_previous_window();
    }
    sync_typing_hook_armed(&app, &state);
}

#[tauri::command]
fn dismiss_main_window(app: AppHandle, state: State<'_, AppState>, restore_focus: bool) {
    if let Some(win) = app.get_webview_window("main") {
        if state.tray_ready.load(Ordering::SeqCst) {
            let _ = win.hide();
        } else {
            let _ = win.minimize();
        }
    }
    if restore_focus {
        platform::restore_previous_window();
    }
    sync_typing_hook_armed(&app, &state);
}

#[tauri::command]
fn resize_floating_window(app: AppHandle, label: String, width: f64, height: f64) {
    if label != "staging" && label != "selection" {
        return;
    }
    if let Some(win) = app.get_webview_window(&label) {
        let _ = win.set_size(Size::Logical(LogicalSize::new(width, height)));
    }
}

#[tauri::command]
fn open_settings_window(app: AppHandle) {
    bring_main_window_to_front(&app);
    let _ = app.emit("open-settings", ());
}

#[tauri::command]
fn show_staging_manual(app: AppHandle) {
    platform::capture_previous_window();
    let anchor = platform::locate_active_anchor();
    open_staging_window(&app, anchor, false);
}

#[tauri::command]
fn copy_to_clipboard(text: String) -> Result<(), String> {
    platform::set_clipboard_text(&text)
}

// MARK: - Window & Shortcut Orchestration

fn sync_typing_hook_armed(app: &AppHandle, state: &AppState) {
    let cfg = state.config_store.get();
    let staging_open = state.staging_visible.load(Ordering::SeqCst);
    let selection_focused = app
        .get_webview_window("selection")
        .and_then(|w| w.is_focused().ok())
        .unwrap_or(false);
    let main_focused = app
        .get_webview_window("main")
        .and_then(|w| w.is_focused().ok())
        .unwrap_or(false);

    let arm =
        cfg.is_translation_mode_enabled && !staging_open && !selection_focused && !main_focused;
    platform::set_typing_hook_armed(arm);
}

fn open_staging_window(app: &AppHandle, anchor: Option<AnchorRect>, from_typing_hook: bool) {
    let state = app.state::<AppState>();
    platform::set_typing_hook_armed(false);

    // Notify selection popup on blur so unpinned popups close cleanly while pinned reference popups stay visible
    if state.selection_visible.load(Ordering::SeqCst) {
        let _ = app.emit_to("selection", "selection-blur", ());
    }

    let Some(win) = app.get_webview_window("staging") else {
        platform::cancel_typing_handoff();
        return;
    };

    position_floating_window(&win, anchor, 520.0, 136.0, true);

    let payload = StagingOpenPayload { from_typing_hook };
    if let Ok(mut pending) = state.pending_staging_open.lock() {
        *pending = Some(payload.clone());
    }

    state.staging_visible.store(true, Ordering::SeqCst);
    let _ = win.show();
    let _ = win.set_focus();
    platform::bring_window_to_front(raw_hwnd_of(&win));
    let _ = app.emit_to("staging", "staging-open", payload);
}

fn trigger_selection_translation(app: &AppHandle) {
    let state = app.state::<AppState>();
    let cfg = state.config_store.get();
    if !cfg.is_selection_translate_enabled {
        return;
    }

    platform::capture_previous_window();
    let anchor = platform::locate_active_anchor();
    let app_handle = app.clone();

    tauri::async_runtime::spawn(async move {
        let text = tokio::task::spawn_blocking(platform::read_selected_text)
            .await
            .ok()
            .flatten();

        let Some(selected) = text else {
            return;
        };
        let (src, tgt) = infer_selection_languages(&selected);

        let st = app_handle.state::<AppState>();
        platform::set_typing_hook_armed(false);

        if let Some(win) = app_handle.get_webview_window("selection") {
            position_floating_window(&win, anchor, 470.0, 270.0, false);

            let payload = SelectionOpenPayload {
                text: selected,
                source_language: src,
                target_language: tgt,
            };
            if let Ok(mut pending) = st.pending_selection_open.lock() {
                *pending = Some(payload.clone());
            }

            st.selection_visible.store(true, Ordering::SeqCst);
            let _ = win.show();
            let _ = win.set_focus();
            platform::bring_window_to_front(raw_hwnd_of(&win));
            let _ = app_handle.emit_to("selection", "selection-open", payload);
        }
    });
}

fn register_hotkeys(app: &AppHandle, cfg: &AppConfig, strict: bool) -> Result<(), String> {
    // Parse and validate all three hotkeys BEFORE unregistering existing working shortcuts!
    let trigger_shortcut: Shortcut = cfg
        .trigger_hotkey
        .parse()
        .map_err(|_| format!("无效的暂存区快捷键：{}", cfg.trigger_hotkey))?;
    let selection_shortcut: Shortcut = cfg
        .selection_hotkey
        .parse()
        .map_err(|_| format!("无效的划词快捷键：{}", cfg.selection_hotkey))?;
    let main_shortcut: Shortcut = cfg
        .main_window_hotkey
        .parse()
        .map_err(|_| format!("无效的主窗口快捷键：{}", cfg.main_window_hotkey))?;

    if trigger_shortcut == selection_shortcut
        || trigger_shortcut == main_shortcut
        || selection_shortcut == main_shortcut
    {
        return Err("暂存区、划词翻译与主窗口快捷键不能重复".into());
    }

    let gs = app.global_shortcut();
    let _ = gs.unregister_all();

    let mut errors: Vec<String> = Vec::new();

    if let Err(e) = gs.on_shortcut(trigger_shortcut, move |app, _shortcut, event| {
        if event.state() != ShortcutState::Pressed {
            return;
        }
        let st = app.state::<AppState>();
        if st.staging_visible.load(Ordering::SeqCst) {
            platform::cancel_typing_handoff();
            st.staging_visible.store(false, Ordering::SeqCst);
            if let Some(w) = app.get_webview_window("staging") {
                let _ = w.hide();
            }
            let _ = app.emit_to("staging", "staging-reset", ());
            platform::restore_previous_window();
            sync_typing_hook_armed(app, &st);
        } else {
            platform::capture_previous_window();
            let anchor = platform::locate_active_anchor();
            open_staging_window(app, anchor, false);
        }
    }) {
        errors.push(format!(
            "无法注册暂存区热键 {}（可能已被系统或其他软件占用）：{e}",
            cfg.trigger_hotkey
        ));
    }

    if let Err(e) = gs.on_shortcut(selection_shortcut, move |app, _shortcut, event| {
        if event.state() != ShortcutState::Pressed {
            return;
        }
        trigger_selection_translation(app);
    }) {
        errors.push(format!("无法注册划词热键 {}：{e}", cfg.selection_hotkey));
    }

    if let Err(e) = gs.on_shortcut(main_shortcut, move |app, _shortcut, event| {
        if event.state() != ShortcutState::Pressed {
            return;
        }
        bring_main_window_to_front(app);
    }) {
        errors.push(format!(
            "无法注册主窗口热键 {}：{e}",
            cfg.main_window_hotkey
        ));
    }

    if strict && !errors.is_empty() {
        return Err(errors.join("；"));
    }

    Ok(())
}

fn setup_tray(app: &AppHandle) -> tauri::Result<()> {
    let open_main = MenuItemBuilder::with_id("open_main", "打开翻译窗口").build(app)?;
    let show_staging = MenuItemBuilder::with_id("show_staging", "呼出打字暂存区").build(app)?;
    let toggle_mode = MenuItemBuilder::with_id("toggle_mode", "切换打字暂存自动弹出").build(app)?;
    let open_settings = MenuItemBuilder::with_id("open_settings", "偏好设置...").build(app)?;
    let quit = MenuItemBuilder::with_id("quit", "退出 ChatTrans").build(app)?;

    let menu = MenuBuilder::new(app)
        .item(&open_main)
        .item(&show_staging)
        .separator()
        .item(&toggle_mode)
        .item(&open_settings)
        .separator()
        .item(&quit)
        .build()?;

    let icon = Image::from_bytes(include_bytes!("../icons/32x32.png"))?;

    TrayIconBuilder::new()
        .icon(icon)
        .tooltip("ChatTrans · 左键打开翻译窗口 · 右键打开菜单")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id().as_ref() {
            "open_main" => {
                bring_main_window_to_front(app);
            }
            "show_staging" => {
                platform::capture_previous_window();
                let anchor = platform::locate_active_anchor();
                open_staging_window(app, anchor, false);
            }
            "toggle_mode" => {
                let st = app.state::<AppState>();
                let (updated, _) = st
                    .config_store
                    .update(|c| c.is_translation_mode_enabled = !c.is_translation_mode_enabled);
                sync_typing_hook_armed(app, &st);
                let _ = app.emit("config-updated", &updated);
            }
            "open_settings" => {
                bring_main_window_to_front(app);
                let _ = app.emit("open-settings", ());
            }
            "quit" => {
                platform::stop_typing_hook();
                app.exit(0);
            }
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                bring_main_window_to_front(tray.app_handle());
            }
        })
        .build(app)?;

    Ok(())
}

pub fn run() {
    let config_store = Arc::new(ConfigStore::new(None));
    let translation_service = Arc::new(TranslationService::new(Arc::clone(&config_store)));

    tauri::Builder::default()
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .manage(AppState {
            config_store,
            translation_service,
            staging_visible: AtomicBool::new(false),
            selection_visible: AtomicBool::new(false),
            tray_ready: AtomicBool::new(false),
            pending_staging_open: Mutex::new(None),
            pending_selection_open: Mutex::new(None),
        })
        .invoke_handler(tauri::generate_handler![
            get_config,
            update_config,
            get_capabilities,
            translate_text,
            test_connection,
            clear_cache,
            staging_ready_for_replay,
            take_pending_staging_open,
            take_pending_selection_open,
            commit_staging_text,
            dismiss_staging,
            dismiss_selection,
            dismiss_main_window,
            resize_floating_window,
            open_settings_window,
            show_staging_manual,
            copy_to_clipboard,
        ])
        .setup(|app| {
            let handle = app.handle().clone();
            let tray_ok = setup_tray(&handle).is_ok();
            app.state::<AppState>()
                .tray_ready
                .store(tray_ok, Ordering::SeqCst);

            let cfg = app.state::<AppState>().config_store.get();
            // Register all 3 hotkeys independently on startup so one conflict never blocks the others
            let _ = register_hotkeys(&handle, &cfg, false);

            // Start native typing hook (Windows WH_KEYBOARD_LL + UIA focus watcher)
            let cb_handle = handle.clone();
            platform::start_typing_hook(Arc::new(move |anchor| {
                let h = cb_handle.clone();
                let _ = cb_handle.run_on_main_thread(move || {
                    open_staging_window(&h, anchor, true);
                });
            }));

            let st = app.state::<AppState>();
            sync_typing_hook_armed(&handle, &st);
            Ok(())
        })
        .on_window_event(|window, event| {
            let label = window.label().to_string();
            let app = window.app_handle();
            match event {
                WindowEvent::CloseRequested { api, .. } if label == "main" => {
                    let st = app.state::<AppState>();
                    // Only hide-to-tray when tray icon actually succeeded (prevents unreachable headless process on Linux!)
                    if st.tray_ready.load(Ordering::SeqCst) {
                        api.prevent_close();
                        let _ = window.hide();
                        sync_typing_hook_armed(app, &st);
                    } else {
                        platform::stop_typing_hook();
                    }
                }
                WindowEvent::CloseRequested { api, .. } if label == "staging" => {
                    api.prevent_close();
                    platform::cancel_typing_handoff();
                    let st = app.state::<AppState>();
                    st.staging_visible.store(false, Ordering::SeqCst);
                    let _ = window.hide();
                    sync_typing_hook_armed(app, &st);
                }
                WindowEvent::CloseRequested { api, .. } if label == "selection" => {
                    api.prevent_close();
                    let st = app.state::<AppState>();
                    st.selection_visible.store(false, Ordering::SeqCst);
                    let _ = window.hide();
                    sync_typing_hook_armed(app, &st);
                }
                WindowEvent::Focused(focused) => {
                    let st = app.state::<AppState>();
                    if label == "main" {
                        sync_typing_hook_armed(app, &st);
                    } else if label == "staging"
                        && !focused
                        && st.staging_visible.load(Ordering::SeqCst)
                    {
                        let _ = app.emit_to("staging", "staging-blur", ());
                    } else if label == "selection" {
                        sync_typing_hook_armed(app, &st);
                        if !focused && st.selection_visible.load(Ordering::SeqCst) {
                            let _ = app.emit_to("selection", "selection-blur", ());
                        }
                    }
                }
                _ => {}
            }
        })
        .run(tauri::generate_context!())
        .expect("error while running ChatTrans desktop");
}
