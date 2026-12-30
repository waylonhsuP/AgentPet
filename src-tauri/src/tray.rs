use crate::state::{AgentSummaryDto, AppState};
use crate::window::{
    open_or_focus_new_agent_window, reset_dock_position, sync_dock_auto_hide,
    toggle_dock_visibility,
};
use agentpet_core::models::AgentState;
use std::sync::Arc;
use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem, Submenu};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, Wry};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};

pub const TRAY_ID: &str = "agentpet-tray";

pub struct TrayHandles {
    pub status_item: MenuItem<Wry>,
    pub auto_hide_item: CheckMenuItem<Wry>,
    pub style_mixed: CheckMenuItem<Wry>,
    pub style_anime: CheckMenuItem<Wry>,
    pub style_minecraft: CheckMenuItem<Wry>,
    pub layout_grid3: CheckMenuItem<Wry>,
    pub layout_grid4: CheckMenuItem<Wry>,
    pub layout_horizontal: CheckMenuItem<Wry>,
}

pub fn setup_tray(app: &AppHandle, state: &Arc<AppState>) -> tauri::Result<TrayHandles> {
    let prefs = state.ui_preferences();

    let status_item = MenuItem::with_id(app, "tray_status", "AgentPet · 掃描中...", false, None::<&str>)?;
    let new_agent_item = MenuItem::with_id(app, "tray_new_agent", "新增 Agent...", true, None::<&str>)?;
    let toggle_dock_item = MenuItem::with_id(app, "tray_toggle_dock", "顯示 / 隱藏浮動視窗", true, None::<&str>)?;
    let auto_hide_item = CheckMenuItem::with_id(
        app,
        "tray_auto_hide",
        "無 Agent 時自動隱藏",
        true,
        prefs.auto_hide_when_empty,
        None::<&str>,
    )?;
    let mark_all_read_item = MenuItem::with_id(app, "tray_mark_all_read", "全部標記已讀", true, None::<&str>)?;

    // Avatar style submenu
    let style_mixed = CheckMenuItem::with_id(
        app,
        "tray_style_mixed",
        "混合（動漫 + Minecraft）",
        true,
        prefs.avatar_style_mode == "mixed",
        None::<&str>,
    )?;
    let style_anime = CheckMenuItem::with_id(
        app,
        "tray_style_anime",
        "只用動漫角色（15 款）",
        true,
        prefs.avatar_style_mode == "animeOnly",
        None::<&str>,
    )?;
    let style_minecraft = CheckMenuItem::with_id(
        app,
        "tray_style_minecraft",
        "只用 Minecraft 臉（50 款）",
        true,
        prefs.avatar_style_mode == "minecraftOnly",
        None::<&str>,
    )?;
    let style_submenu = Submenu::with_items(
        app,
        "角色風格",
        true,
        &[&style_mixed, &style_anime, &style_minecraft],
    )?;

    // Dock layout submenu
    let layout_grid3 = CheckMenuItem::with_id(
        app,
        "tray_layout_grid3",
        "九宮格（3 欄）",
        true,
        prefs.dock_layout_mode == "grid3",
        None::<&str>,
    )?;
    let layout_grid4 = CheckMenuItem::with_id(
        app,
        "tray_layout_grid4",
        "寬網格（4 欄）",
        true,
        prefs.dock_layout_mode == "grid4",
        None::<&str>,
    )?;
    let layout_horizontal = CheckMenuItem::with_id(
        app,
        "tray_layout_horizontal",
        "單排橫列",
        true,
        prefs.dock_layout_mode == "horizontal",
        None::<&str>,
    )?;
    let layout_submenu = Submenu::with_items(
        app,
        "排列方式",
        true,
        &[&layout_grid3, &layout_grid4, &layout_horizontal],
    )?;

    let reroll_item = MenuItem::with_id(app, "tray_reroll", "隨機換臉", true, None::<&str>)?;
    let reset_pos_item = MenuItem::with_id(app, "tray_reset_pos", "重置視窗位置", true, None::<&str>)?;
    let quit_item = MenuItem::with_id(app, "tray_quit", "結束 AgentPet", true, None::<&str>)?;

    let sep1 = PredefinedMenuItem::separator(app)?;
    let sep2 = PredefinedMenuItem::separator(app)?;
    let sep3 = PredefinedMenuItem::separator(app)?;

    let menu = Menu::with_items(
        app,
        &[
            &status_item,
            &sep1,
            &new_agent_item,
            &toggle_dock_item,
            &auto_hide_item,
            &mark_all_read_item,
            &sep2,
            &style_submenu,
            &layout_submenu,
            &reroll_item,
            &reset_pos_item,
            &sep3,
            &quit_item,
        ],
    )?;

    let icon = tauri::image::Image::from_bytes(include_bytes!("../icons/32x32.png"))?;

    TrayIconBuilder::with_id(TRAY_ID)
        .icon(icon)
        .tooltip("AgentPet")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                let app = tray.app_handle();
                let state = app.state::<Arc<AppState>>();
                toggle_dock_visibility(app, &state);
            }
        })
        .on_menu_event(|app, event| {
            handle_tray_menu_event(app, event.id().as_ref());
        })
        .build(app)?;

    Ok(TrayHandles {
        status_item,
        auto_hide_item,
        style_mixed,
        style_anime,
        style_minecraft,
        layout_grid3,
        layout_grid4,
        layout_horizontal,
    })
}

pub fn update_tray_summary(app: &AppHandle, agents: &[AgentSummaryDto]) {
    let working = agents.iter().filter(|a| a.state == AgentState::Working).count();
    let waiting = agents.iter().filter(|a| a.state == AgentState::Waiting).count();
    let unread = agents.iter().filter(|a| a.has_unread).count();
    let idle = agents.iter().filter(|a| a.state == AgentState::Idle).count();

    let summary = if agents.is_empty() {
        "AgentPet · 目前無執行中的 Agent".to_string()
    } else {
        format!("AgentPet · {working} 執行中 / {waiting} 待確認 / {unread} 未讀 / {idle} 閒置")
    };

    if let Some(handles) = app.try_state::<TrayHandles>() {
        let _ = handles.status_item.set_text(&summary);
    }
    if let Some(tray) = app.tray_by_id(TRAY_ID) {
        let _ = tray.set_tooltip(Some(&summary));
    }
}

fn handle_tray_menu_event(app: &AppHandle, id: &str) {
    let state = app.state::<Arc<AppState>>();
    match id {
        "tray_new_agent" => {
            let app_clone = app.clone();
            tauri::async_runtime::spawn(async move {
                let _ = open_or_focus_new_agent_window(&app_clone);
            });
        }
        "tray_toggle_dock" => {
            toggle_dock_visibility(app, &state);
        }
        "tray_auto_hide" => {
            let prefs = state.update_preferences(|p| {
                p.auto_hide_when_empty = !p.auto_hide_when_empty;
            });
            if let Some(handles) = app.try_state::<TrayHandles>() {
                let _ = handles.auto_hide_item.set_checked(prefs.auto_hide_when_empty);
            }
            let _ = app.emit("ui-preferences-changed", &prefs);
            let agents = state.build_agent_summaries();
            sync_dock_auto_hide(app, &state, agents.len());
        }
        "tray_mark_all_read" => {
            state.mark_all_read();
            let agents = state.build_agent_summaries();
            let _ = app.emit("agents-updated", &agents);
            update_tray_summary(app, &agents);
        }
        "tray_style_mixed" | "tray_style_anime" | "tray_style_minecraft" => {
            let mode = match id {
                "tray_style_anime" => "animeOnly",
                "tray_style_minecraft" => "minecraftOnly",
                _ => "mixed",
            };
            let prefs = state.update_preferences(|p| {
                p.avatar_style_mode = mode.to_string();
            });
            if let Some(handles) = app.try_state::<TrayHandles>() {
                let _ = handles.style_mixed.set_checked(mode == "mixed");
                let _ = handles.style_anime.set_checked(mode == "animeOnly");
                let _ = handles.style_minecraft.set_checked(mode == "minecraftOnly");
            }
            let _ = app.emit("ui-preferences-changed", &prefs);
        }
        "tray_layout_grid3" | "tray_layout_grid4" | "tray_layout_horizontal" => {
            let layout = match id {
                "tray_layout_grid4" => "grid4",
                "tray_layout_horizontal" => "horizontal",
                _ => "grid3",
            };
            let prefs = state.update_preferences(|p| {
                p.dock_layout_mode = layout.to_string();
            });
            if let Some(handles) = app.try_state::<TrayHandles>() {
                let _ = handles.layout_grid3.set_checked(layout == "grid3");
                let _ = handles.layout_grid4.set_checked(layout == "grid4");
                let _ = handles.layout_horizontal.set_checked(layout == "horizontal");
            }
            let _ = app.emit("ui-preferences-changed", &prefs);
        }
        "tray_reroll" => {
            let prefs = state.update_preferences(|p| {
                p.reroll_nonce = p.reroll_nonce.wrapping_add(1);
                p.avatar_overrides.clear();
            });
            let _ = app.emit("ui-preferences-changed", &prefs);
        }
        "tray_reset_pos" => {
            reset_dock_position(app, &state);
        }
        "tray_quit" => {
            request_graceful_quit(app.clone(), Arc::clone(&state));
        }
        _ => {}
    }
}

pub fn request_graceful_quit(app: AppHandle, state: Arc<AppState>) {
    let live_workers = state.worker_registry.active_snapshots().len();
    if live_workers > 0 {
        let app_for_cb = app.clone();
        let state_for_cb = Arc::clone(&state);
        app.dialog()
            .message(format!(
                "目前仍有 {live_workers} 隻由 AgentPet 託管的結構化 Worker 正在執行中。結束 AgentPet 將會優雅終止這些 Worker 並清理控制權杖，確定要結束嗎？"
            ))
            .title("確定要結束 AgentPet？")
            .kind(MessageDialogKind::Warning)
            .buttons(MessageDialogButtons::OkCancelCustom(
                "結束並關閉 Worker".to_string(),
                "取消".to_string(),
            ))
            .show(move |confirmed| {
                if confirmed {
                    shutdown_and_exit(app_for_cb, state_for_cb);
                }
            });
    } else {
        shutdown_and_exit(app, state);
    }
}

pub fn shutdown_and_exit(app: AppHandle, state: Arc<AppState>) {
    tauri::async_runtime::spawn(async move {
        state.worker_registry.stop_all(false).await;
        let server = state.control_server.lock().unwrap().take();
        if let Some(srv) = server {
            srv.stop().await;
        }
        app.exit(0);
    });
}
