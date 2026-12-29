use crate::state::AppState;
use std::sync::Arc;
use tauri::{
    AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, WebviewUrl, WebviewWindow,
    WebviewWindowBuilder, WindowEvent,
};

pub const DOCK_LABEL: &str = "dock";
pub const CHAT_LABEL: &str = "chat";
pub const NEW_AGENT_LABEL: &str = "new-agent";

/// Applies platform-specific floating Dock behaviors:
/// - Windows: `WS_EX_TOOLWINDOW` (strip `WS_EX_APPWINDOW`) so Dock never shows in Taskbar or Alt+Tab.
/// - macOS: visible across all Desktop Spaces and full-screen spaces.
pub fn apply_platform_dock_style(window: &WebviewWindow) {
    #[cfg(target_os = "macos")]
    {
        let _ = window.set_visible_on_all_workspaces(true);
    }

    #[cfg(target_os = "windows")]
    {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetWindowLongPtrW, SetWindowLongPtrW, SetWindowPos, GWL_EXSTYLE, SWP_FRAMECHANGED,
            SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER, WS_EX_APPWINDOW,
            WS_EX_TOOLWINDOW,
        };

        if let Ok(raw) = window.hwnd() {
            let hwnd: HWND = raw.0 as HWND;
            unsafe {
                let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
                let next = (style | (WS_EX_TOOLWINDOW as isize)) & !(WS_EX_APPWINDOW as isize);
                SetWindowLongPtrW(hwnd, GWL_EXSTYLE, next);
                SetWindowPos(
                    hwnd,
                    std::ptr::null_mut(),
                    0,
                    0,
                    0,
                    0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
                );
            }
        }
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        let _ = window;
    }
}

/// Applies platform behaviors for interactive panels (Chat / New Agent) while keeping
/// full keyboard input focusability on Windows and macOS.
pub fn apply_platform_panel_style(window: &WebviewWindow) {
    #[cfg(target_os = "macos")]
    {
        let _ = window.set_visible_on_all_workspaces(true);
    }

    #[cfg(not(target_os = "macos"))]
    {
        let _ = window;
    }
}

pub fn restore_dock_position(window: &WebviewWindow, state: &AppState) {
    if let Some((x, y)) = state.dock_position() {
        let _ = window.set_position(LogicalPosition::new(x, y));
        return;
    }
    place_dock_default_corner(window);
}

pub fn place_dock_default_corner(window: &WebviewWindow) {
    if let Ok(Some(monitor)) = window.primary_monitor() {
        let scale = monitor.scale_factor();
        let screen_w = monitor.size().width as f64 / scale;
        let screen_h = monitor.size().height as f64 / scale;
        let x = (screen_w - 320.0).max(24.0);
        let y = (screen_h - 210.0).max(48.0);
        let _ = window.set_position(LogicalPosition::new(x, y));
    }
}

pub fn reset_dock_position(app: &AppHandle, state: &AppState) {
    state.clear_dock_position();
    if let Some(dock) = app.get_webview_window(DOCK_LABEL) {
        place_dock_default_corner(&dock);
        state.set_dock_user_hidden(false);
        let _ = dock.show();
    }
}

pub fn toggle_dock_visibility(app: &AppHandle, state: &AppState) {
    let Some(dock) = app.get_webview_window(DOCK_LABEL) else {
        return;
    };
    let visible = dock.is_visible().unwrap_or(true);
    if visible {
        state.set_dock_user_hidden(true);
        let _ = dock.hide();
    } else {
        state.set_dock_user_hidden(false);
        let _ = dock.show();
    }
}

pub fn sync_dock_auto_hide(app: &AppHandle, state: &AppState, agent_count: usize) {
    if state.is_dock_user_hidden() {
        return;
    }
    let prefs = state.ui_preferences();
    let Some(dock) = app.get_webview_window(DOCK_LABEL) else {
        return;
    };
    if prefs.auto_hide_when_empty && agent_count == 0 {
        let _ = dock.hide();
    } else if !dock.is_visible().unwrap_or(true) {
        let _ = dock.show();
    }
}

pub fn open_or_focus_chat_window(app: &AppHandle, pid: i32) -> Result<(), String> {
    if let Some(win) = app.get_webview_window(CHAT_LABEL) {
        let _ = win.emit("open-chat-pid", pid);
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
        return Ok(());
    }

    let url = WebviewUrl::App(format!("index.html#/chat?pid={pid}").into());
    let win = WebviewWindowBuilder::new(app, CHAT_LABEL, url)
        .title("AgentPet Chat")
        .inner_size(500.0, 620.0)
        .min_inner_size(380.0, 420.0)
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .resizable(true)
        .focused(true)
        .center()
        .build()
        .map_err(|e| format!("無法建立對話視窗：{e}"))?;

    let app_for_close = app.clone();
    win.on_window_event(move |event| {
        if matches!(
            event,
            WindowEvent::CloseRequested { .. } | WindowEvent::Destroyed
        ) {
            app_for_close
                .state::<Arc<AppState>>()
                .set_active_chat_pid(None);
        }
    });

    apply_platform_panel_style(&win);
    let _ = win.set_focus();
    Ok(())
}

pub fn open_or_focus_new_agent_window(app: &AppHandle) -> Result<(), String> {
    if let Some(win) = app.get_webview_window(NEW_AGENT_LABEL) {
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
        return Ok(());
    }

    let url = WebviewUrl::App("index.html#/new-agent".into());
    let win = WebviewWindowBuilder::new(app, NEW_AGENT_LABEL, url)
        .title("新增 Agent")
        .inner_size(460.0, 580.0)
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .resizable(false)
        .focused(true)
        .center()
        .build()
        .map_err(|e| format!("無法建立新增 Agent 視窗：{e}"))?;

    apply_platform_panel_style(&win);
    let _ = win.set_focus();
    Ok(())
}

pub fn resize_dock(app: &AppHandle, width: f64, height: f64) -> Result<(), String> {
    let Some(dock) = app.get_webview_window(DOCK_LABEL) else {
        return Ok(());
    };
    let clamped_w = width.clamp(196.0, 1100.0);
    let clamped_h = height.clamp(120.0, 760.0);
    dock.set_size(LogicalSize::new(clamped_w, clamped_h))
        .map_err(|e| format!("調整 Dock 視窗大小失敗：{e}"))
}
