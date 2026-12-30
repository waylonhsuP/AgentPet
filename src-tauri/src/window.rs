use crate::state::{abbreviate_home_path, AppState, TooltipPayload};
use std::sync::Arc;
use tauri::{
    AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, WebviewUrl, WebviewWindow,
    WebviewWindowBuilder, WindowEvent,
};

pub const DOCK_LABEL: &str = "dock";
pub const CHAT_LABEL: &str = "chat";
pub const NEW_AGENT_LABEL: &str = "new-agent";
pub const TOOLTIP_LABEL: &str = "tooltip";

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

/// Applies platform-specific non-focusable, click-through overlay style for the hover tooltip window.
pub fn apply_platform_tooltip_style(window: &WebviewWindow) {
    let _ = window.set_ignore_cursor_events(true);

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
            WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TRANSPARENT,
        };

        if let Ok(raw) = window.hwnd() {
            let hwnd: HWND = raw.0 as HWND;
            unsafe {
                let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
                let add = (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT) as isize;
                let next = (style | add) & !(WS_EX_APPWINDOW as isize);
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
    hide_tooltip_window(app, state);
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
        hide_tooltip_window(app, state);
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
        hide_tooltip_window(app, state);
        let _ = dock.hide();
    } else if !dock.is_visible().unwrap_or(true) {
        let _ = dock.show();
    }
}

pub const CHAT_DEFAULT_WIDTH: f64 = 500.0;
pub const CHAT_DEFAULT_HEIGHT: f64 = 620.0;
const NEW_AGENT_WIDTH: f64 = 460.0;
const NEW_AGENT_HEIGHT: f64 = 580.0;
const TOOLTIP_WIDTH: f64 = 282.0;
const TOOLTIP_HEIGHT: f64 = 186.0;

/// Pure geometry helper: anchors a panel `(win_w, win_h)` above the Dock right-aligned
/// (falling back below Dock if above has insufficient space), then clamps within the
/// monitor's work area `[area_x..area_x+area_w, area_y..area_y+area_h]`.
pub fn anchor_rect_in_work_area(
    dock_x: f64,
    dock_y: f64,
    dock_w: f64,
    dock_h: f64,
    win_w: f64,
    win_h: f64,
    area_x: f64,
    area_y: f64,
    area_w: f64,
    area_h: f64,
) -> (f64, f64) {
    const GAP: f64 = 10.0;
    const MARGIN: f64 = 8.0;

    let min_x = area_x + MARGIN;
    let min_y = area_y + MARGIN;
    let max_x = (area_x + area_w - win_w - MARGIN).max(min_x);
    let max_y = (area_y + area_h - win_h - MARGIN).max(min_y);

    let desired_x = dock_x + dock_w - win_w;
    let above_y = dock_y - win_h - GAP;
    let desired_y = if above_y >= min_y {
        above_y
    } else {
        dock_y + dock_h + GAP
    };

    (desired_x.clamp(min_x, max_x), desired_y.clamp(min_y, max_y))
}

/// Computes an anchor logical position near the `dock` window on the Dock's current monitor.
pub fn compute_anchor_position_near_dock(
    app: &AppHandle,
    width: f64,
    height: f64,
) -> Option<LogicalPosition<f64>> {
    let dock = app.get_webview_window(DOCK_LABEL)?;
    let monitor = dock
        .current_monitor()
        .ok()
        .flatten()
        .or_else(|| dock.primary_monitor().ok().flatten())?;
    let scale = monitor.scale_factor().max(0.5);

    let dock_pos = dock.outer_position().ok()?;
    let dock_size = dock.outer_size().ok()?;
    let area = monitor.work_area();

    let (x, y) = anchor_rect_in_work_area(
        dock_pos.x as f64 / scale,
        dock_pos.y as f64 / scale,
        dock_size.width as f64 / scale,
        dock_size.height as f64 / scale,
        width,
        height,
        area.position.x as f64 / scale,
        area.position.y as f64 / scale,
        area.size.width as f64 / scale,
        area.size.height as f64 / scale,
    );
    Some(LogicalPosition::new(x, y))
}

fn is_window_on_dock_monitor(app: &AppHandle, win: &WebviewWindow) -> bool {
    let Some(dock) = app.get_webview_window(DOCK_LABEL) else {
        return true;
    };
    let Ok(Some(dock_mon)) = dock.current_monitor() else {
        return true;
    };
    let Ok(Some(win_mon)) = win.current_monitor() else {
        return false;
    };
    let d_area = dock_mon.work_area();
    let w_area = win_mon.work_area();
    if d_area.position.x != w_area.position.x
        || d_area.position.y != w_area.position.y
        || d_area.size.width != w_area.size.width
        || d_area.size.height != w_area.size.height
    {
        return false;
    }
    // Also ensure window isn't lost completely off-screen
    if let (Ok(pos), Ok(size)) = (win.outer_position(), win.outer_size()) {
        let right = pos.x + size.width as i32;
        let bottom = pos.y + size.height as i32;
        let area_right = d_area.position.x + d_area.size.width as i32;
        let area_bottom = d_area.position.y + d_area.size.height as i32;
        if right < d_area.position.x + 40
            || pos.x > area_right - 40
            || bottom < d_area.position.y + 40
            || pos.y > area_bottom - 40
        {
            return false;
        }
    }
    true
}

fn reposition_if_outside_dock_monitor(app: &AppHandle, win: &WebviewWindow, fallback_w: f64, fallback_h: f64) {
    if !is_window_on_dock_monitor(app, win) {
        let scale = win.scale_factor().unwrap_or(1.0).max(0.5);
        let (w, h) = win
            .outer_size()
            .map(|s| (s.width as f64 / scale, s.height as f64 / scale))
            .unwrap_or((fallback_w, fallback_h));
        if let Some(pos) = compute_anchor_position_near_dock(app, w, h) {
            let _ = win.set_position(pos);
        }
    }
}

pub fn open_or_focus_chat_window(app: &AppHandle, pid: i32) -> Result<(), String> {
    if let Some(state) = app.try_state::<Arc<AppState>>() {
        hide_tooltip_window(app, &state);
    }

    if let Some(win) = app.get_webview_window(CHAT_LABEL) {
        let _ = win.emit("open-chat-pid", pid);
        reposition_if_outside_dock_monitor(app, &win, CHAT_DEFAULT_WIDTH, CHAT_DEFAULT_HEIGHT);
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
        return Ok(());
    }

    let anchor = compute_anchor_position_near_dock(app, CHAT_DEFAULT_WIDTH, CHAT_DEFAULT_HEIGHT);
    let url = WebviewUrl::App(format!("index.html#/chat?pid={pid}").into());
    let mut builder = WebviewWindowBuilder::new(app, CHAT_LABEL, url)
        .title("AgentPet Chat")
        .inner_size(CHAT_DEFAULT_WIDTH, CHAT_DEFAULT_HEIGHT)
        .min_inner_size(380.0, 420.0)
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .resizable(true)
        .focused(true);

    if let Some(pos) = anchor {
        builder = builder.position(pos.x, pos.y);
    }

    let win = builder
        .build()
        .map_err(|e| format!("無法建立對話視窗：{e}"))?;

    if let Some(pos) = anchor {
        let _ = win.set_position(pos);
    }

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
    if let Some(state) = app.try_state::<Arc<AppState>>() {
        hide_tooltip_window(app, &state);
    }

    if let Some(win) = app.get_webview_window(NEW_AGENT_LABEL) {
        reposition_if_outside_dock_monitor(app, &win, NEW_AGENT_WIDTH, NEW_AGENT_HEIGHT);
        let _ = win.unminimize();
        let _ = win.show();
        let _ = win.set_focus();
        return Ok(());
    }

    let anchor = compute_anchor_position_near_dock(app, NEW_AGENT_WIDTH, NEW_AGENT_HEIGHT);
    let url = WebviewUrl::App("index.html#/new-agent".into());
    let mut builder = WebviewWindowBuilder::new(app, NEW_AGENT_LABEL, url)
        .title("新增 Agent")
        .inner_size(NEW_AGENT_WIDTH, NEW_AGENT_HEIGHT)
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .resizable(false)
        .focused(true);

    if let Some(pos) = anchor {
        builder = builder.position(pos.x, pos.y);
    }

    let win = builder
        .build()
        .map_err(|e| format!("無法建立新增 Agent 視窗：{e}"))?;

    if let Some(pos) = anchor {
        let _ = win.set_position(pos);
    }

    apply_platform_panel_style(&win);
    let _ = win.set_focus();
    Ok(())
}

/// Pure geometry helper for hover tooltip placement relative to a Dock buddy card.
/// Prefers placing directly above the card (horizontally centered), falls back below,
/// or beside the card when both vertical sides are tight, always clamped to work area.
/// Returns `(x, y, placement)` where `placement` is `"above"` or `"below"`.
#[allow(clippy::too_many_arguments)]
pub fn tooltip_rect_in_work_area(
    card_x: f64,
    card_y: f64,
    card_w: f64,
    card_h: f64,
    tip_w: f64,
    tip_h: f64,
    area_x: f64,
    area_y: f64,
    area_w: f64,
    area_h: f64,
) -> (f64, f64, &'static str) {
    const GAP: f64 = 6.0;
    const MARGIN: f64 = 8.0;

    let min_x = area_x + MARGIN;
    let min_y = area_y + MARGIN;
    let max_x = (area_x + area_w - tip_w - MARGIN).max(min_x);
    let max_y = (area_y + area_h - tip_h - MARGIN).max(min_y);

    let centered_x = (card_x + (card_w - tip_w) / 2.0).clamp(min_x, max_x);
    let above_y = card_y - tip_h - GAP;
    if above_y >= min_y {
        return (centered_x, above_y.clamp(min_y, max_y), "above");
    }

    let below_y = card_y + card_h + GAP;
    if below_y <= max_y {
        return (centered_x, below_y.clamp(min_y, max_y), "below");
    }

    // Both above and below are tight: place beside the card (prefer left, else right)
    let left_x = card_x - tip_w - GAP;
    let side_x = if left_x >= min_x {
        left_x
    } else {
        (card_x + card_w + GAP).clamp(min_x, max_x)
    };
    let centered_y = (card_y + (card_h - tip_h) / 2.0).clamp(min_y, max_y);
    (side_x, centered_y, "above")
}

fn compute_tooltip_anchor(
    app: &AppHandle,
    card_rel_x: f64,
    card_rel_y: f64,
    card_w: f64,
    card_h: f64,
) -> Option<(LogicalPosition<f64>, &'static str)> {
    let dock = app.get_webview_window(DOCK_LABEL)?;
    let monitor = dock
        .current_monitor()
        .ok()
        .flatten()
        .or_else(|| dock.primary_monitor().ok().flatten())?;
    let scale = monitor.scale_factor().max(0.5);

    let dock_pos = dock.outer_position().ok()?;
    let area = monitor.work_area();

    let card_x = dock_pos.x as f64 / scale + card_rel_x;
    let card_y = dock_pos.y as f64 / scale + card_rel_y;

    let (x, y, placement) = tooltip_rect_in_work_area(
        card_x,
        card_y,
        card_w,
        card_h,
        TOOLTIP_WIDTH,
        TOOLTIP_HEIGHT,
        area.position.x as f64 / scale,
        area.position.y as f64 / scale,
        area.size.width as f64 / scale,
        area.size.height as f64 / scale,
    );
    Some((LogicalPosition::new(x, y), placement))
}

pub fn show_or_update_tooltip_window(
    app: &AppHandle,
    state: &AppState,
    pid: i32,
    card_x: f64,
    card_y: f64,
    card_w: f64,
    card_h: f64,
) -> Result<(), String> {
    let Some(agent) = state
        .build_agent_summaries()
        .into_iter()
        .find(|a| a.pid == pid)
    else {
        hide_tooltip_window(app, state);
        return Ok(());
    };

    let Some((pos, placement)) = compute_tooltip_anchor(app, card_x, card_y, card_w, card_h) else {
        return Ok(());
    };

    let abbreviated_cwd = agent
        .cwd
        .as_deref()
        .map(abbreviate_home_path)
        .filter(|s| !s.is_empty());

    let payload = TooltipPayload {
        agent,
        abbreviated_cwd,
        placement: placement.to_string(),
    };
    state.set_tooltip_payload(Some(payload.clone()));

    let win = if let Some(existing) = app.get_webview_window(TOOLTIP_LABEL) {
        existing
    } else {
        let url = WebviewUrl::App("index.html#/tooltip".into());
        let created = WebviewWindowBuilder::new(app, TOOLTIP_LABEL, url)
            .title("AgentPet Tooltip")
            .inner_size(TOOLTIP_WIDTH, TOOLTIP_HEIGHT)
            .position(pos.x, pos.y)
            .decorations(false)
            .transparent(true)
            .shadow(false)
            .always_on_top(true)
            .resizable(false)
            .skip_taskbar(true)
            .focused(false)
            .focusable(false)
            .visible(false)
            .build()
            .map_err(|e| format!("無法建立懸浮提示視窗：{e}"))?;
        apply_platform_tooltip_style(&created);
        created
    };

    let _ = win.set_ignore_cursor_events(true);
    let _ = win.set_position(pos);
    let _ = win.emit("tooltip-updated", Some(&payload));
    let _ = win.show();
    Ok(())
}

pub fn hide_tooltip_window(app: &AppHandle, state: &AppState) {
    state.set_tooltip_payload(None);
    if let Some(win) = app.get_webview_window(TOOLTIP_LABEL) {
        let _ = win.emit("tooltip-updated", Option::<TooltipPayload>::None);
        let _ = win.hide();
    }
}

pub fn reset_chat_window_size(window: &WebviewWindow) -> Result<(), String> {
    window
        .set_size(LogicalSize::new(CHAT_DEFAULT_WIDTH, CHAT_DEFAULT_HEIGHT))
        .map_err(|e| format!("重設對話視窗大小失敗：{e}"))
}

pub fn resize_dock(app: &AppHandle, width: f64, height: f64) -> Result<(), String> {
    let Some(dock) = app.get_webview_window(DOCK_LABEL) else {
        return Ok(());
    };
    let clamped_w = width.clamp(104.0, 1280.0);
    let clamped_h = height.clamp(104.0, 900.0);
    dock.set_size(LogicalSize::new(clamped_w, clamped_h))
        .map_err(|e| format!("調整 Dock 視窗大小失敗：{e}"))
}
