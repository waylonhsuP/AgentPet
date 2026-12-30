use crate::focus;
use crate::state::{AgentDetailDto, AgentSummaryDto, AppState, AvatarOverride, TooltipPayload, UiPreferences};
use crate::tray::update_tray_summary;
use crate::window::{
    hide_tooltip_window, open_or_focus_chat_window, open_or_focus_new_agent_window,
    reset_chat_window_size as reset_chat_size, resize_dock, show_or_update_tooltip_window,
    sync_dock_auto_hide,
};
use agentpet_core::chat::{SessionCatalogRoots, SessionHistoryCatalog};
use agentpet_core::launch::{AgentLaunchRequest, AgentLauncher};
use agentpet_core::models::{
    AgentModelCatalog, AgentModelOption, AgentPermissionMode, ResumableSessionSummary,
    SlashCommandDecision, SlashCommandGuard,
};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem, Submenu};
use tauri::{AppHandle, Emitter, Manager, State, WebviewWindow};
use tauri_plugin_dialog::DialogExt;

fn broadcast_agents(app: &AppHandle, state: &AppState) -> Vec<AgentSummaryDto> {
    let agents = state.build_agent_summaries();
    let _ = app.emit("agents-updated", &agents);
    update_tray_summary(app, &agents);
    sync_dock_auto_hide(app, state, agents.len());
    agents
}

#[tauri::command]
pub fn get_agents(state: State<'_, Arc<AppState>>) -> Vec<AgentSummaryDto> {
    state.build_agent_summaries()
}

#[tauri::command]
pub fn get_agent_detail(
    state: State<'_, Arc<AppState>>,
    pid: i32,
    max_messages: Option<usize>,
) -> Result<AgentDetailDto, String> {
    let limit = max_messages.unwrap_or(120).clamp(1, 200);
    state
        .build_agent_detail(pid, limit)
        .ok_or_else(|| format!("找不到 PID {pid} 對應的 Agent。"))
}

#[tauri::command]
pub fn get_ui_preferences(state: State<'_, Arc<AppState>>) -> UiPreferences {
    state.ui_preferences()
}

#[tauri::command]
pub fn set_active_chat_pid(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: Option<i32>,
) {
    state.set_active_chat_pid(pid);
    broadcast_agents(&app, &state);
}

#[tauri::command]
pub fn mark_agent_read(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    agent_id: String,
) {
    state.mark_agent_read(&agent_id);
    broadcast_agents(&app, &state);
}

#[tauri::command]
pub fn mark_all_read(app: AppHandle, state: State<'_, Arc<AppState>>) {
    state.mark_all_read();
    broadcast_agents(&app, &state);
}

#[tauri::command]
pub fn get_model_presets(provider_id: String) -> Vec<AgentModelOption> {
    AgentModelCatalog::presets(&provider_id)
}

#[tauri::command]
pub async fn get_provider_availability() -> HashMap<String, bool> {
    tokio::task::spawn_blocking(|| {
        let mut map = HashMap::new();
        for provider in ["claude", "codex", "agy"] {
            map.insert(
                provider.to_string(),
                AgentLauncher::is_command_available(provider),
            );
        }
        map
    })
    .await
    .unwrap_or_default()
}

#[tauri::command]
pub fn get_recent_folders(state: State<'_, Arc<AppState>>) -> Vec<String> {
    state.recent_folders()
}

#[tauri::command]
pub async fn pick_folder(app: AppHandle) -> Result<Option<String>, String> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    app.dialog().file().pick_folder(move |picked| {
        let path = picked.and_then(|fp| fp.into_path().ok()).map(|p| p.to_string_lossy().into_owned());
        let _ = tx.send(path);
    });
    rx.await.map_err(|_| "資料夾選擇已取消".to_string())
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn spawn_structured_worker(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    provider_id: String,
    directory_path: String,
    model: Option<String>,
    initial_prompt: Option<String>,
    resume_session_id: Option<String>,
    permission_mode: AgentPermissionMode,
) -> Result<AgentSummaryDto, String> {
    let trimmed_dir = directory_path.trim().to_string();
    if trimmed_dir.is_empty() || !std::path::Path::new(&trimmed_dir).is_dir() {
        return Err("所選專案資料夾不存在或無法存取。".to_string());
    }
    let snap = state
        .worker_registry
        .spawn(
            &provider_id,
            &trimmed_dir,
            model.as_deref(),
            initial_prompt.as_deref(),
            None, // GUI user-launched worker (unlimited quota)
            resume_session_id.as_deref(),
            permission_mode,
        )
        .await
        .map_err(|e| e.to_string())?;

    state.record_recent_folder(&trimmed_dir);
    let agents = broadcast_agents(&app, &state);
    agents
        .into_iter()
        .find(|a| a.pid == snap.pid)
        .ok_or_else(|| "Worker 已啟動，但無法建立狀態摘要。".to_string())
}

#[tauri::command]
pub fn launch_external_terminal(
    state: State<'_, Arc<AppState>>,
    provider_id: String,
    directory_path: String,
    model: Option<String>,
    resume_session_id: Option<String>,
    permission_mode: AgentPermissionMode,
) -> Result<(), String> {
    let req = AgentLaunchRequest::new(
        provider_id,
        directory_path.clone(),
        model,
        resume_session_id,
        permission_mode,
    );
    let res = AgentLauncher::launch(&req);
    if res.success {
        state.record_recent_folder(&directory_path);
        Ok(())
    } else {
        Err(res
            .error_message
            .unwrap_or_else(|| "啟動外部終端失敗。".to_string()))
    }
}

#[tauri::command]
pub async fn send_worker_message(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    text: String,
) -> Result<String, String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok("ok".to_string());
    }
    if trimmed.eq_ignore_ascii_case("/clear") || trimmed.eq_ignore_ascii_case("/new") {
        return Ok("__START_FRESH__".to_string());
    }

    match SlashCommandGuard::evaluate(trimmed) {
        SlashCommandDecision::Allow => {
            state
                .worker_registry
                .send(pid, trimmed)
                .await
                .map_err(|e| e.to_string())?;
            broadcast_agents(&app, &state);
            Ok("ok".to_string())
        }
        SlashCommandDecision::RouteToModelSwitch { model: Some(m) } => {
            Ok(format!("__SWITCH_MODEL__:{m}"))
        }
        SlashCommandDecision::RouteToModelSwitch { model: None } => Err(
            "請使用上方 Model 選單切換模型，或輸入 `/model <模型名稱>`。".to_string(),
        ),
        SlashCommandDecision::RouteToSessionResume { session_id: Some(sid) } => {
            Ok(format!("__RESUME_SESSION__:{sid}"))
        }
        SlashCommandDecision::RouteToSessionResume { session_id: None } => {
            Ok("__OPEN_HISTORY__".to_string())
        }
        SlashCommandDecision::BlockInteractiveTui { command } => Err(format!(
            "`{command}` 需要原生終端互動選單，無法在結構化對話框中執行；請改用「新增 Agent → 外部終端」操作。"
        )),
    }
}

#[tauri::command]
pub async fn respond_worker_approval(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    request_id: String,
    allow: bool,
) -> Result<(), String> {
    state
        .worker_registry
        .respond_approval(pid, &request_id, allow)
        .await
        .map_err(|e| e.to_string())?;
    broadcast_agents(&app, &state);
    Ok(())
}

#[tauri::command]
pub async fn set_worker_permission_mode(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    mode: AgentPermissionMode,
) -> Result<(), String> {
    state
        .worker_registry
        .set_permission_mode(pid, mode)
        .await
        .map_err(|e| e.to_string())?;
    broadcast_agents(&app, &state);
    Ok(())
}

async fn switch_worker_model_inner(
    app: &AppHandle,
    state: &AppState,
    pid: i32,
    model: &str,
) -> Result<AgentSummaryDto, String> {
    let snap = state
        .worker_registry
        .snapshot(pid)
        .filter(|s| !s.exited)
        .ok_or_else(|| "僅結構化 Worker 支援於對話框切換模型；外部終端請跳轉回原終端操作。".to_string())?;

    if snap.cwd.trim().is_empty() {
        return Err("無法取得 Worker 工作目錄，無法切換模型。".to_string());
    }

    let normalized_model = model.trim();
    let model_opt = (!normalized_model.is_empty()).then_some(normalized_model);
    let new_snap = state
        .worker_registry
        .spawn(
            &snap.provider_id,
            &snap.cwd,
            model_opt,
            None,
            snap.owner_pid,
            snap.cli_session_id.as_deref(),
            snap.permission_mode,
        )
        .await
        .map_err(|e| format!("切換模型失敗：{e}"))?;

    let _ = state.worker_registry.stop(pid, false).await;
    let agents = broadcast_agents(app, state);
    agents
        .into_iter()
        .find(|a| a.pid == new_snap.pid)
        .ok_or_else(|| "模型已切換，但找不到新 Worker 狀態。".to_string())
}

#[tauri::command]
pub async fn switch_worker_model(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    model: String,
) -> Result<AgentSummaryDto, String> {
    switch_worker_model_inner(&app, &state, pid, &model).await
}

#[tauri::command]
pub fn list_resumable_sessions(
    state: State<'_, Arc<AppState>>,
    provider_id: String,
    cwd: String,
    current_session_id: Option<String>,
    excluding_pid: Option<i32>,
) -> Vec<ResumableSessionSummary> {
    let active_ids: HashSet<String> = state
        .worker_registry
        .active_snapshots()
        .into_iter()
        .filter(|s| Some(s.pid) != excluding_pid)
        .filter_map(|s| s.cli_session_id)
        .collect();
    SessionHistoryCatalog::list_sessions(
        &provider_id,
        &cwd,
        25,
        current_session_id.as_deref(),
        &active_ids,
        &SessionCatalogRoots::default(),
    )
}

async fn resume_worker_session_inner(
    app: &AppHandle,
    state: &AppState,
    pid: i32,
    session_id: &str,
) -> Result<AgentSummaryDto, String> {
    let snap = state
        .worker_registry
        .snapshot(pid)
        .filter(|s| !s.exited)
        .ok_or_else(|| "找不到可接續歷史對話的結構化 Worker。".to_string())?;
    let new_snap = state
        .worker_registry
        .spawn(
            &snap.provider_id,
            &snap.cwd,
            snap.model.as_deref(),
            None,
            snap.owner_pid,
            Some(session_id),
            snap.permission_mode,
        )
        .await
        .map_err(|e| format!("接續歷史對話失敗：{e}"))?;

    let _ = state.worker_registry.stop(pid, false).await;
    let agents = broadcast_agents(app, state);
    agents
        .into_iter()
        .find(|a| a.pid == new_snap.pid)
        .ok_or_else(|| "歷史對話已接續，但找不到新 Worker 狀態。".to_string())
}

#[tauri::command]
pub async fn resume_worker_session(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    session_id: String,
) -> Result<AgentSummaryDto, String> {
    resume_worker_session_inner(&app, &state, pid, &session_id).await
}

#[tauri::command]
pub async fn start_fresh_worker_session(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
) -> Result<AgentSummaryDto, String> {
    let snap = state
        .worker_registry
        .snapshot(pid)
        .filter(|s| !s.exited)
        .ok_or_else(|| "找不到結構化 Worker。".to_string())?;
    let new_snap = state
        .worker_registry
        .spawn(
            &snap.provider_id,
            &snap.cwd,
            snap.model.as_deref(),
            None,
            snap.owner_pid,
            None,
            snap.permission_mode,
        )
        .await
        .map_err(|e| format!("開啟新對話失敗：{e}"))?;

    let _ = state.worker_registry.stop(pid, false).await;
    let agents = broadcast_agents(&app, &state);
    agents
        .into_iter()
        .find(|a| a.pid == new_snap.pid)
        .ok_or_else(|| "新對話已開啟，但找不到新 Worker 狀態。".to_string())
}

#[tauri::command]
pub async fn terminate_agent(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    force: bool,
) -> Result<bool, String> {
    if state.worker_registry.is_structured_worker(pid) {
        let stopped = state.worker_registry.stop(pid, force).await;
        broadcast_agents(&app, &state);
        return Ok(stopped);
    }

    let ok = terminate_external_pid(pid, force);
    state.remove_external_agent(pid);
    broadcast_agents(&app, &state);
    Ok(ok)
}

#[tauri::command]
pub fn focus_agent_window(state: State<'_, Arc<AppState>>, pid: i32) -> Result<(), String> {
    let Some((agent, is_structured)) = state.find_agent_instance(pid) else {
        return Err(format!("找不到 PID {pid} 對應的 Agent。"));
    };
    let pref = state.preferred_ide();
    focus::focus_agent(&agent, is_structured, pref.as_deref())
}

#[tauri::command]
pub fn open_project_in_ide(state: State<'_, Arc<AppState>>, cwd: String) -> Result<(), String> {
    let pref = state.preferred_ide();
    focus::open_project_in_ide(&cwd, pref.as_deref())
}

#[tauri::command]
pub async fn open_chat_window(app: AppHandle, pid: i32) -> Result<(), String> {
    open_or_focus_chat_window(&app, pid)
}

#[tauri::command]
pub async fn open_new_agent_window(app: AppHandle) -> Result<(), String> {
    open_or_focus_new_agent_window(&app)
}

#[tauri::command]
pub fn close_current_window(window: WebviewWindow) -> Result<(), String> {
    window
        .close()
        .map_err(|e| format!("關閉視窗失敗：{e}"))
}

const ANIME_MENU_ITEMS: &[(&str, &str)] = &[
    ("gojo", "五條悟（咒術迴戰）"),
    ("luffy", "魯夫（海賊王）"),
    ("tanjiro", "炭治郎（鬼滅之刃）"),
    ("nezuko", "禰豆子（鬼滅之刃）"),
    ("naruto", "鳴人（火影忍者）"),
    ("miku", "初音未來（Vocaloid）"),
    ("frieren", "芙莉蓮（葬送的芙莉蓮）"),
    ("anya", "安妮亞（間諜家家酒）"),
    ("goku", "孫悟空（七龍珠）"),
    ("pikachu", "皮卡丘（寶可夢）"),
    ("chopper", "喬巴（海賊王）"),
    ("pochita", "波奇塔（鏈鋸人）"),
    ("chiikawa", "吉伊卡哇（吉伊卡哇）"),
    ("hachiware", "小八貓（吉伊卡哇）"),
    ("usagi", "烏薩奇（吉伊卡哇）"),
];

/// Mirrors `ui/src/pixel/palettes.ts` FNV-1a hash so the native submenu checkmark matches
/// the currently rendered anime character even before an explicit override is saved.
fn current_anime_character_for_agent(
    agent_id: &str,
    prefs: &UiPreferences,
) -> Option<String> {
    let seed = match prefs.avatar_overrides.get(agent_id) {
        Some(AvatarOverride::Anime { character }) => return Some(character.clone()),
        Some(AvatarOverride::Reroll { nonce }) => {
            format!("{agent_id}#{}#r{nonce}", prefs.reroll_nonce)
        }
        None => format!("{agent_id}#{}", prefs.reroll_nonce),
    };

    if prefs.avatar_style_mode == "minecraftOnly" {
        return None;
    }

    let mut h: u32 = 2166136261;
    for unit in seed.encode_utf16() {
        h ^= unit as u32;
        h = h.wrapping_mul(16777619);
    }

    let len = ANIME_MENU_ITEMS.len() as u32;
    if prefs.avatar_style_mode == "animeOnly" {
        return Some(ANIME_MENU_ITEMS[(h % len) as usize].0.to_string());
    }
    if h % 100 < 55 {
        return Some(ANIME_MENU_ITEMS[((h >> 3) % len) as usize].0.to_string());
    }
    None
}

#[tauri::command]
pub fn start_dock_drag(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    window: WebviewWindow,
) -> Result<(), String> {
    hide_tooltip_window(&app, &state);
    window
        .start_dragging()
        .map_err(|e| format!("拖曳視窗失敗：{e}"))
}

#[tauri::command]
pub fn resize_dock_window(app: AppHandle, width: f64, height: f64) -> Result<(), String> {
    resize_dock(&app, width, height)
}

#[tauri::command]
pub async fn show_agent_tooltip(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
    pid: i32,
    card_x: f64,
    card_y: f64,
    card_w: f64,
    card_h: f64,
) -> Result<(), String> {
    show_or_update_tooltip_window(&app, &state, pid, card_x, card_y, card_w, card_h)
}

#[tauri::command]
pub fn hide_agent_tooltip(app: AppHandle, state: State<'_, Arc<AppState>>) {
    hide_tooltip_window(&app, &state);
}

#[tauri::command]
pub fn get_tooltip_data(state: State<'_, Arc<AppState>>) -> Option<TooltipPayload> {
    state.tooltip_payload()
}

#[tauri::command]
pub fn reset_chat_window_size(window: WebviewWindow) -> Result<(), String> {
    reset_chat_size(&window)
}

#[tauri::command]
pub async fn show_agent_context_menu(
    app: AppHandle,
    window: WebviewWindow,
    state: State<'_, Arc<AppState>>,
    pid: i32,
) -> Result<(), String> {
    hide_tooltip_window(&app, &state);

    let Some(agent) = state
        .build_agent_summaries()
        .into_iter()
        .find(|a| a.pid == pid)
    else {
        return Err(format!("找不到 PID {pid} 對應的 Agent。"));
    };

    let prefs = state.ui_preferences();
    let menu = Menu::new(&app).map_err(|e| format!("建立右鍵選單失敗：{e}"))?;

    if agent.has_unread {
        let item = MenuItem::with_id(
            &app,
            format!("ctx:{pid}:mark_read"),
            "標記已讀",
            true,
            None::<&str>,
        )
        .map_err(|e| e.to_string())?;
        menu.append(&item).map_err(|e| e.to_string())?;
        let sep = PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?;
        menu.append(&sep).map_err(|e| e.to_string())?;
    }

    let open_chat = MenuItem::with_id(
        &app,
        format!("ctx:{pid}:open_chat"),
        "開啟對話框",
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    menu.append(&open_chat).map_err(|e| e.to_string())?;

    let focus_label = if agent.is_structured_worker {
        "開啟專案視窗"
    } else {
        "跳轉原終端"
    };
    let focus_item = MenuItem::with_id(
        &app,
        format!("ctx:{pid}:focus"),
        focus_label,
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    menu.append(&focus_item).map_err(|e| e.to_string())?;

    if agent.cwd.as_deref().map(|s| !s.trim().is_empty()).unwrap_or(false) {
        let installed_ides = tokio::task::spawn_blocking(focus::detect_installed_ides)
            .await
            .unwrap_or_default();
        let preferred_ide = state.preferred_ide();
        let active_ide_name = preferred_ide
            .as_deref()
            .and_then(|pref| {
                installed_ides
                    .iter()
                    .find(|i| i.path.eq_ignore_ascii_case(pref))
                    .map(|i| i.name.clone())
                    .or_else(|| {
                        std::path::Path::new(pref)
                            .file_stem()
                            .map(|s| s.to_string_lossy().into_owned())
                    })
            })
            .or_else(|| installed_ides.first().map(|i| i.name.clone()));
        let open_ide_label = active_ide_name
            .map(|name| format!("用 {name} 開啟此專案"))
            .unwrap_or_else(|| "用 IDE 開啟".to_string());

        let ide_item = MenuItem::with_id(
            &app,
            format!("ctx:{pid}:open_ide"),
            open_ide_label,
            true,
            None::<&str>,
        )
        .map_err(|e| e.to_string())?;
        menu.append(&ide_item).map_err(|e| e.to_string())?;

        let ide_submenu =
            Submenu::new(&app, "選擇指定 IDE 開啟", true).map_err(|e| e.to_string())?;
        let mut preferred_matched_installed = false;
        for ide in &installed_ides {
            let checked = preferred_ide
                .as_deref()
                .map(|p| p.eq_ignore_ascii_case(&ide.path))
                .unwrap_or(false);
            if checked {
                preferred_matched_installed = true;
            }
            let item = CheckMenuItem::with_id(
                &app,
                format!("ctx:{pid}:ide_path:{}", ide.path),
                &ide.name,
                true,
                checked,
                None::<&str>,
            )
            .map_err(|e| e.to_string())?;
            ide_submenu.append(&item).map_err(|e| e.to_string())?;
        }
        let mut has_ide_entries = !installed_ides.is_empty();
        if !preferred_matched_installed {
            if let Some(ref pref) = preferred_ide {
                if std::path::Path::new(pref).exists() {
                    let custom_name = std::path::Path::new(pref)
                        .file_stem()
                        .map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or_else(|| pref.clone());
                    let item = CheckMenuItem::with_id(
                        &app,
                        format!("ctx:{pid}:ide_path:{pref}"),
                        custom_name,
                        true,
                        true,
                        None::<&str>,
                    )
                    .map_err(|e| e.to_string())?;
                    ide_submenu.append(&item).map_err(|e| e.to_string())?;
                    has_ide_entries = true;
                }
            }
        }
        if has_ide_entries {
            let sep = PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?;
            ide_submenu.append(&sep).map_err(|e| e.to_string())?;
        }
        let custom_ide_item = MenuItem::with_id(
            &app,
            format!("ctx:{pid}:pick_custom_ide"),
            "選擇其他應用程式...",
            true,
            None::<&str>,
        )
        .map_err(|e| e.to_string())?;
        ide_submenu
            .append(&custom_ide_item)
            .map_err(|e| e.to_string())?;
        menu.append(&ide_submenu).map_err(|e| e.to_string())?;
    }

    if agent.is_structured_worker {
        let presets = AgentModelCatalog::presets(&agent.provider_id);
        if !presets.is_empty() {
            let sep = PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?;
            menu.append(&sep).map_err(|e| e.to_string())?;

            let submenu = Submenu::new(&app, "切換模型", true).map_err(|e| e.to_string())?;
            let current_model = agent.model.as_deref().unwrap_or("").trim().to_lowercase();
            for opt in presets {
                let label = if opt.detail.is_empty() {
                    opt.label.clone()
                } else {
                    format!("{}（{}）", opt.label, opt.detail)
                };
                let checked = if opt.id.is_empty() {
                    current_model.is_empty()
                } else {
                    current_model == opt.id.to_lowercase()
                };
                let model_item = CheckMenuItem::with_id(
                    &app,
                    format!("ctx:{pid}:model:{}", opt.id),
                    label,
                    true,
                    checked,
                    None::<&str>,
                )
                .map_err(|e| e.to_string())?;
                submenu.append(&model_item).map_err(|e| e.to_string())?;
            }
            menu.append(&submenu).map_err(|e| e.to_string())?;
        }
    }

    // Per-agent avatar actions (aligned with Swift AgentBuddyCard)
    let sep_avatar = PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?;
    menu.append(&sep_avatar).map_err(|e| e.to_string())?;

    let reroll_item = MenuItem::with_id(
        &app,
        format!("ctx:{pid}:reroll_avatar"),
        "隨機換一張臉",
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    menu.append(&reroll_item).map_err(|e| e.to_string())?;

    let anime_submenu = Submenu::new(&app, "指定動漫角色", true).map_err(|e| e.to_string())?;
    let current_anime = current_anime_character_for_agent(&agent.id, &prefs);
    for (char_id, label) in ANIME_MENU_ITEMS {
        let checked = current_anime.as_deref() == Some(*char_id);
        let item = CheckMenuItem::with_id(
            &app,
            format!("ctx:{pid}:anime:{char_id}"),
            *label,
            true,
            checked,
            None::<&str>,
        )
        .map_err(|e| e.to_string())?;
        anime_submenu.append(&item).map_err(|e| e.to_string())?;
    }
    menu.append(&anime_submenu).map_err(|e| e.to_string())?;

    let sep_end = PredefinedMenuItem::separator(&app).map_err(|e| e.to_string())?;
    menu.append(&sep_end).map_err(|e| e.to_string())?;

    let term_item = MenuItem::with_id(
        &app,
        format!("ctx:{pid}:terminate"),
        format!("關閉 Agent (PID {pid})"),
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    menu.append(&term_item).map_err(|e| e.to_string())?;

    let kill_item = MenuItem::with_id(
        &app,
        format!("ctx:{pid}:force_kill"),
        "強制結束",
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    menu.append(&kill_item).map_err(|e| e.to_string())?;

    window
        .popup_menu(&menu)
        .map_err(|e| format!("顯示原生右鍵選單失敗：{e}"))
}

pub fn handle_agent_context_menu_event(app: &AppHandle, raw_id: &str) {
    let Some(rest) = raw_id.strip_prefix("ctx:") else {
        return;
    };
    let Some((pid_str, action)) = rest.split_once(':') else {
        return;
    };
    let Ok(pid) = pid_str.parse::<i32>() else {
        return;
    };

    let state = Arc::clone(app.state::<Arc<AppState>>().inner());
    let app_handle = app.clone();

    if let Some(model_id) = action.strip_prefix("model:") {
        let model_owned = model_id.to_string();
        tauri::async_runtime::spawn(async move {
            if let Ok(updated) =
                switch_worker_model_inner(&app_handle, &state, pid, &model_owned).await
            {
                let _ = open_or_focus_chat_window(&app_handle, updated.pid);
            }
        });
        return;
    }

    if let Some(ide_path) = action.strip_prefix("ide_path:") {
        let ide_owned = ide_path.to_string();
        state.set_preferred_ide(Some(ide_owned.clone()));
        if let Some((agent, _)) = state.find_agent_instance(pid) {
            if let Some(cwd) = agent.cwd {
                tauri::async_runtime::spawn(async move {
                    let _ = tokio::task::spawn_blocking(move || {
                        focus::open_project_in_specific_ide(&cwd, &ide_owned)
                    })
                    .await;
                });
            }
        }
        return;
    }

    if let Some(character) = action.strip_prefix("anime:") {
        if let Some((agent, _)) = state.find_agent_instance(pid) {
            let prefs = state.set_agent_anime_avatar(&agent.id(), character);
            let _ = app_handle.emit("ui-preferences-changed", &prefs);
        }
        return;
    }

    match action {
        "mark_read" => {
            if let Some((agent, _)) = state.find_agent_instance(pid) {
                state.mark_agent_read(&agent.id());
                broadcast_agents(&app_handle, &state);
            }
        }
        "open_chat" => {
            tauri::async_runtime::spawn(async move {
                let _ = open_or_focus_chat_window(&app_handle, pid);
            });
        }
        "focus" => {
            if let Some((agent, is_structured)) = state.find_agent_instance(pid) {
                let pref = state.preferred_ide();
                tauri::async_runtime::spawn(async move {
                    let _ = tokio::task::spawn_blocking(move || {
                        focus::focus_agent(&agent, is_structured, pref.as_deref())
                    })
                    .await;
                });
            }
        }
        "open_ide" => {
            if let Some((agent, _)) = state.find_agent_instance(pid) {
                if let Some(cwd) = agent.cwd {
                    let pref = state.preferred_ide();
                    tauri::async_runtime::spawn(async move {
                        let _ = tokio::task::spawn_blocking(move || {
                            focus::open_project_in_ide(&cwd, pref.as_deref())
                        })
                        .await;
                    });
                }
            }
        }
        "pick_custom_ide" => {
            let cwd_opt = state
                .find_agent_instance(pid)
                .and_then(|(agent, _)| agent.cwd);
            let app_for_dialog = app_handle.clone();
            let state_for_dialog = Arc::clone(&state);
            #[allow(unused_mut)]
            let mut builder = app_for_dialog
                .dialog()
                .file()
                .set_title("選擇 IDE 應用程式");
            #[cfg(target_os = "macos")]
            {
                builder = builder.set_directory("/Applications");
            }
            #[cfg(target_os = "windows")]
            {
                builder = builder.add_filter("應用程式", &["exe", "cmd", "bat"]);
            }
            builder.pick_file(move |picked| {
                let Some(path) = picked.and_then(|fp| fp.into_path().ok()) else {
                    return;
                };
                let ide_path = path.to_string_lossy().into_owned();
                state_for_dialog.set_preferred_ide(Some(ide_path.clone()));
                if let Some(cwd) = cwd_opt {
                    tauri::async_runtime::spawn(async move {
                        let _ = tokio::task::spawn_blocking(move || {
                            focus::open_project_in_specific_ide(&cwd, &ide_path)
                        })
                        .await;
                    });
                }
            });
        }
        "reroll_avatar" => {
            if let Some((agent, _)) = state.find_agent_instance(pid) {
                let prefs = state.reroll_agent_avatar(&agent.id());
                let _ = app_handle.emit("ui-preferences-changed", &prefs);
            }
        }
        "terminate" | "force_kill" => {
            let force = action == "force_kill";
            tauri::async_runtime::spawn(async move {
                if state.worker_registry.is_structured_worker(pid) {
                    let _ = state.worker_registry.stop(pid, force).await;
                } else {
                    let _ = terminate_external_pid(pid, force);
                    state.remove_external_agent(pid);
                }
                broadcast_agents(&app_handle, &state);
            });
        }
        _ => {}
    }
}

fn terminate_external_pid(pid: i32, force: bool) -> bool {
    if pid <= 1 {
        return false;
    }
    #[cfg(unix)]
    {
        let sig = if force { libc::SIGKILL } else { libc::SIGTERM };
        unsafe { libc::kill(pid, sig) == 0 }
    }
    #[cfg(target_os = "windows")]
    {
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::System::Threading::{
            OpenProcess, TerminateProcess, PROCESS_TERMINATE,
        };
        let _ = force;
        unsafe {
            let handle = OpenProcess(PROCESS_TERMINATE, 0, pid as u32);
            if handle.is_null() {
                return false;
            }
            let ok = TerminateProcess(handle, 1) != 0;
            CloseHandle(handle);
            ok
        }
    }
}
