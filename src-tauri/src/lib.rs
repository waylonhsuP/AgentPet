pub mod commands;
pub mod focus;
pub mod state;
pub mod tray;
pub mod window;

use crate::state::{AppState, StreamDeltaPayload};
use crate::tray::{setup_tray, update_tray_summary};
use crate::window::{
    apply_platform_dock_style, restore_dock_position, sync_dock_auto_hide, DOCK_LABEL,
};
use agentpet_core::control::{LocalControlServer, LocalControlServerConfig};
use agentpet_core::transport::RegistryNotification;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tauri::{Emitter, Manager, RunEvent, WindowEvent};

pub fn run() {
    #[cfg(unix)]
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }

    let app_state = AppState::new();
    let state_for_setup = Arc::clone(&app_state);
    let state_for_events = Arc::clone(&app_state);

    let app = tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(app_state)
        .invoke_handler(tauri::generate_handler![
            commands::get_agents,
            commands::get_agent_detail,
            commands::get_ui_preferences,
            commands::set_active_chat_pid,
            commands::mark_agent_read,
            commands::mark_all_read,
            commands::get_model_presets,
            commands::get_provider_availability,
            commands::get_recent_folders,
            commands::pick_folder,
            commands::spawn_structured_worker,
            commands::launch_external_terminal,
            commands::send_worker_message,
            commands::respond_worker_approval,
            commands::set_worker_permission_mode,
            commands::switch_worker_model,
            commands::list_resumable_sessions,
            commands::resume_worker_session,
            commands::start_fresh_worker_session,
            commands::terminate_agent,
            commands::focus_agent_window,
            commands::open_project_in_ide,
            commands::open_chat_window,
            commands::open_new_agent_window,
            commands::close_current_window,
            commands::start_dock_drag,
            commands::resize_dock_window,
            commands::show_agent_tooltip,
            commands::hide_agent_tooltip,
            commands::get_tooltip_data,
            commands::reset_chat_window_size,
            commands::show_agent_context_menu,
        ])
        .setup(move |app| {
            let handle = app.handle().clone();

            // Setup native system tray icon + menu
            let tray_handles = setup_tray(&handle, &state_for_setup)?;
            app.manage(tray_handles);

            // Handle native popup context menu clicks for Dock agents
            app.on_menu_event(|app_handle, event| {
                commands::handle_agent_context_menu_event(app_handle, event.id().as_ref());
            });

            // Configure main floating Dock window
            if let Some(dock) = app.get_webview_window(DOCK_LABEL) {
                apply_platform_dock_style(&dock);
                restore_dock_position(&dock, &state_for_setup);

                let dock_clone = dock.clone();
                let handle_for_move = handle.clone();
                let state_for_move = Arc::clone(&state_for_setup);
                dock.on_window_event(move |event| {
                    if let WindowEvent::Moved(pos) = event {
                        window::hide_tooltip_window(&handle_for_move, &state_for_move);
                        let scale = dock_clone.scale_factor().unwrap_or(1.0);
                        state_for_move
                            .save_dock_position(pos.x as f64 / scale, pos.y as f64 / scale);
                    }
                });
            }

            // Start LocalControlServer (127.0.0.1:17890 + Bearer token)
            let server_state = Arc::clone(&state_for_setup);
            let server_handle = handle.clone();
            tauri::async_runtime::spawn(async move {
                let hook_state = Arc::clone(&server_state);
                let hook_handle = server_handle.clone();
                let on_event = Arc::new(move |ev| {
                    hook_state.record_hook_event(ev);
                    let st = Arc::clone(&hook_state);
                    let app_handle = hook_handle.clone();
                    tauri::async_runtime::spawn(async move {
                        let st_for_scan = Arc::clone(&st);
                        let agents = tokio::task::spawn_blocking(move || {
                            st_for_scan.scan_external_agents()
                        })
                        .await
                        .unwrap_or_default();
                        let _ = app_handle.emit("agents-updated", &agents);
                        update_tray_summary(&app_handle, &agents);
                        sync_dock_auto_hide(&app_handle, &st, agents.len());
                    });
                });

                match LocalControlServer::start(
                    LocalControlServerConfig::default(),
                    Arc::clone(&server_state.control_service),
                    Arc::clone(&server_state.hook_registry),
                    Some(on_event),
                )
                .await
                {
                    Ok(server) => {
                        *server_state.control_server.lock().unwrap() = Some(server);
                    }
                    Err(err) => {
                        eprintln!("[AgentPet] LocalControlServer failed to start: {err}");
                    }
                }
            });

            // Background 2-second external process scanner loop
            let poll_state = Arc::clone(&state_for_setup);
            let poll_handle = handle.clone();
            tauri::async_runtime::spawn(async move {
                let mut ticker = tokio::time::interval(Duration::from_secs(2));
                loop {
                    ticker.tick().await;
                    let st = Arc::clone(&poll_state);
                    let agents = tokio::task::spawn_blocking(move || st.scan_external_agents())
                        .await
                        .unwrap_or_default();
                    let _ = poll_handle.emit("agents-updated", &agents);
                    update_tray_summary(&poll_handle, &agents);
                    sync_dock_auto_hide(&poll_handle, &poll_state, agents.len());
                }
            });

            // Real-time StructuredWorkerRegistry event forwarder (with ~40ms delta throttle)
            let reg_state = Arc::clone(&state_for_setup);
            let reg_handle = handle.clone();
            tauri::async_runtime::spawn(async move {
                let mut rx = reg_state.worker_registry.subscribe();
                let mut last_delta_emit: HashMap<i32, Instant> = HashMap::new();
                let min_delta_interval = Duration::from_millis(40);

                loop {
                    match rx.recv().await {
                        Ok(RegistryNotification::Changed { pid }) => {
                            last_delta_emit.remove(&pid);
                            let agents = reg_state.build_agent_summaries();
                            let _ = reg_handle.emit("agents-updated", &agents);
                            update_tray_summary(&reg_handle, &agents);
                            sync_dock_auto_hide(&reg_handle, &reg_state, agents.len());
                        }
                        Ok(RegistryNotification::StreamDelta {
                            pid,
                            streaming_text,
                        }) => {
                            let now = Instant::now();
                            let should_emit = last_delta_emit
                                .get(&pid)
                                .map(|prev| now.duration_since(*prev) >= min_delta_interval)
                                .unwrap_or(true);
                            if should_emit {
                                last_delta_emit.insert(pid, now);
                                let _ = reg_handle.emit(
                                    "worker-stream-delta",
                                    StreamDeltaPayload {
                                        pid,
                                        streaming_text,
                                    },
                                );
                            }
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                            let agents = reg_state.build_agent_summaries();
                            let _ = reg_handle.emit("agents-updated", &agents);
                            update_tray_summary(&reg_handle, &agents);
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                    }
                }
            });

            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building AgentPet Tauri application");

    app.run(move |_app_handle, event| {
        if let RunEvent::Exit = event {
            // Ensure all workers are gracefully stopped and token file cleaned up on exit.
            let st = Arc::clone(&state_for_events);
            tauri::async_runtime::block_on(async move {
                st.worker_registry.stop_all(false).await;
                let server = st.control_server.lock().unwrap().take();
                if let Some(srv) = server {
                    srv.stop().await;
                }
            });
        }
    });
}

#[cfg(test)]
mod tests {
    use super::state::{AppState, PersistedUiState};
    use agentpet_core::models::{AgentState, HookEvent};
    use tempfile::tempdir;

    #[test]
    fn persisted_ui_state_roundtrips_preferences_and_dock_position() {
        use super::state::AvatarOverride;

        let dir = tempdir().unwrap();
        let path = dir.path().join("ui-state.json");

        let state = AppState::with_state_path(path.clone());
        let prefs = state.update_preferences(|p| {
            p.avatar_style_mode = "animeOnly".to_string();
            p.dock_layout_mode = "grid4".to_string();
            p.auto_hide_when_empty = true;
            p.reroll_nonce = 7;
        });
        assert_eq!(prefs.avatar_style_mode, "animeOnly");
        assert_eq!(prefs.dock_layout_mode, "grid4");
        assert!(prefs.auto_hide_when_empty);
        assert_eq!(prefs.reroll_nonce, 7);

        state.save_dock_position(123.5, 456.25);
        state.record_recent_folder("/tmp/project-a");
        state.record_recent_folder("/tmp/project-b");
        state.record_recent_folder("/tmp/project-a");
        state.set_preferred_ide(Some("/Applications/Cursor.app".to_string()));
        let anime_prefs = state.set_agent_anime_avatar("claude-100", "frieren");
        assert_eq!(
            anime_prefs.avatar_overrides.get("claude-100"),
            Some(&AvatarOverride::Anime {
                character: "frieren".to_string()
            })
        );
        let reroll_prefs = state.reroll_agent_avatar("codex-200");
        assert!(matches!(
            reroll_prefs.avatar_overrides.get("codex-200"),
            Some(AvatarOverride::Reroll { nonce }) if *nonce > 0
        ));

        let reloaded = PersistedUiState::load(&path);
        assert_eq!(reloaded.avatar_style_mode, "animeOnly");
        assert_eq!(reloaded.dock_layout_mode, "grid4");
        assert!(reloaded.auto_hide_when_empty);
        assert_eq!(reloaded.reroll_nonce, 7);
        assert_eq!(reloaded.dock_x, Some(123.5));
        assert_eq!(reloaded.dock_y, Some(456.25));
        assert_eq!(
            reloaded.recent_folders,
            vec!["/tmp/project-a".to_string(), "/tmp/project-b".to_string()]
        );
        assert_eq!(
            reloaded.preferred_ide.as_deref(),
            Some("/Applications/Cursor.app")
        );
        assert_eq!(
            reloaded.avatar_overrides.get("claude-100"),
            Some(&AvatarOverride::Anime {
                character: "frieren".to_string()
            })
        );
    }

    #[test]
    fn anchor_rect_stays_on_secondary_monitor_and_flips_below_when_top_is_tight() {
        use super::window::{anchor_rect_in_work_area, tooltip_rect_in_work_area};

        // Secondary monitor to the right (x: 1920..3840, y: 0..1080), Dock near bottom-right
        let (x, y) = anchor_rect_in_work_area(
            3500.0, 880.0, 300.0, 140.0, 500.0, 620.0, 1920.0, 0.0, 1920.0, 1080.0,
        );
        // Right-aligned to dock: 3500 + 300 - 500 = 3300; above dock: 880 - 620 - 10 = 250
        assert_eq!(x, 3300.0);
        assert_eq!(y, 250.0);

        // Secondary monitor on the left (x: -1920..0, y: 0..1080), Dock near top-left -> flips below Dock and clamps x
        let (x2, y2) = anchor_rect_in_work_area(
            -1900.0, 40.0, 220.0, 120.0, 500.0, 620.0, -1920.0, 0.0, 1920.0, 1080.0,
        );
        assert_eq!(x2, -1912.0); // min_x = -1920 + 8
        assert_eq!(y2, 170.0); // below dock: 40 + 120 + 10

        // Tooltip centered above card on right monitor, clamped to right work area edge
        let (tx, ty, placement) = tooltip_rect_in_work_area(
            3730.0, 860.0, 96.0, 90.0, 282.0, 186.0, 1920.0, 0.0, 1920.0, 1080.0,
        );
        assert_eq!(placement, "above");
        assert_eq!(tx, 3550.0); // 1920 + 1920 - 282 - 8
        assert_eq!(ty, 668.0); // 860 - 186 - 6

        // Tooltip near top edge flips below card
        let (tx2, ty2, placement2) = tooltip_rect_in_work_area(
            2400.0, 20.0, 96.0, 90.0, 282.0, 186.0, 1920.0, 0.0, 1920.0, 1080.0,
        );
        assert_eq!(placement2, "below");
        assert_eq!(tx2, 2307.0); // 2400 + (96 - 282) / 2
        assert_eq!(ty2, 116.0); // 20 + 90 + 6
    }

    #[test]
    fn hook_event_override_and_unread_tracking_work_together() {
        let dir = tempdir().unwrap();
        let state = AppState::with_state_path(dir.path().join("ui-state.json"));

        // Seed an external agent manually
        state
            .external_agents
            .lock()
            .unwrap()
            .push(agentpet_core::models::AgentInstance {
                pid: 4242,
                provider_id: "claude".to_string(),
                cli_display_name: "Claude Code".to_string(),
                theme: agentpet_core::models::AgentTheme::Claude,
                cwd: Some("/tmp/demo".to_string()),
                project_label: "demo".to_string(),
                state: AgentState::Working,
                status_detail: "Working".to_string(),
                status_source: "hook".to_string(),
                last_activity: None,
                started_at: None,
                launch_args: "claude".to_string(),
            });

        let first = state.build_agent_summaries();
        assert_eq!(first.len(), 1);
        assert!(!first[0].has_unread);

        // Transition Working -> Idle while chat is NOT open marks agent unread
        state.external_agents.lock().unwrap()[0].state = AgentState::Idle;
        let second = state.build_agent_summaries();
        assert!(second[0].has_unread);

        // Opening chat for pid clears unread
        state.set_active_chat_pid(Some(4242));
        let third = state.build_agent_summaries();
        assert!(!third[0].has_unread);

        // Record hook event does not panic and stores override
        state.record_hook_event(HookEvent {
            pid: Some(4242),
            provider_id: Some("claude".to_string()),
            cwd: Some("/tmp/demo".to_string()),
            state: AgentState::Waiting,
            detail: Some("Waiting for permission".to_string()),
            ttl_seconds: Some(30.0),
        });
    }
}
