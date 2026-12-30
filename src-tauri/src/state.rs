use agentpet_core::chat::ChatTranscriptReader;
use agentpet_core::control::{
    AgentControlConfig, AgentControlDependencies, AgentControlService, LocalControlServer,
};
use agentpet_core::detection::{
    AgyAgentProvider, ClaudeAgentProvider, CodexAgentProvider, CwdResolver, ProcessScanner,
    UnreadStateTracker,
};
use agentpet_core::hooks::HookSessionRegistry;
use agentpet_core::models::{
    cli_display_name, project_label_for_cwd, user_home_dir, AgentInstance, AgentPermissionMode,
    AgentState, AgentTheme, ApprovalRequest, ChatMessage, HookEvent,
};
use agentpet_core::transport::StructuredWorkerRegistry;
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

const MAX_RECENT_FOLDERS: usize = 12;
const MAX_AVATAR_OVERRIDES: usize = 200;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum AvatarOverride {
    Anime { character: String },
    Reroll { nonce: u64 },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct UiPreferences {
    pub avatar_style_mode: String,
    pub dock_layout_mode: String,
    pub auto_hide_when_empty: bool,
    pub reroll_nonce: u64,
    pub platform: String,
    #[serde(default)]
    pub avatar_overrides: HashMap<String, AvatarOverride>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PersistedUiState {
    #[serde(default = "default_avatar_style")]
    pub avatar_style_mode: String,
    #[serde(default = "default_dock_layout")]
    pub dock_layout_mode: String,
    #[serde(default)]
    pub auto_hide_when_empty: bool,
    #[serde(default)]
    pub reroll_nonce: u64,
    #[serde(default)]
    pub dock_x: Option<f64>,
    #[serde(default)]
    pub dock_y: Option<f64>,
    #[serde(default)]
    pub recent_folders: Vec<String>,
    #[serde(default)]
    pub preferred_ide: Option<String>,
    #[serde(default)]
    pub avatar_overrides: HashMap<String, AvatarOverride>,
}

fn default_avatar_style() -> String {
    "mixed".to_string()
}

fn default_dock_layout() -> String {
    "grid3".to_string()
}

impl Default for PersistedUiState {
    fn default() -> Self {
        Self {
            avatar_style_mode: default_avatar_style(),
            dock_layout_mode: default_dock_layout(),
            auto_hide_when_empty: false,
            reroll_nonce: 0,
            dock_x: None,
            dock_y: None,
            recent_folders: Vec::new(),
            preferred_ide: None,
            avatar_overrides: HashMap::new(),
        }
    }
}

impl PersistedUiState {
    pub fn to_preferences(&self) -> UiPreferences {
        UiPreferences {
            avatar_style_mode: self.avatar_style_mode.clone(),
            dock_layout_mode: self.dock_layout_mode.clone(),
            auto_hide_when_empty: self.auto_hide_when_empty,
            reroll_nonce: self.reroll_nonce,
            platform: current_platform_name().to_string(),
            avatar_overrides: self.avatar_overrides.clone(),
        }
    }

    pub fn load(path: &Path) -> Self {
        std::fs::read_to_string(path)
            .ok()
            .and_then(|raw| serde_json::from_str::<PersistedUiState>(&raw).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, path: &Path) {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string_pretty(self) {
            let _ = std::fs::write(path, json);
        }
    }
}

pub fn current_platform_name() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "macos"
    }
    #[cfg(target_os = "windows")]
    {
        "windows"
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        "linux"
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentSummaryDto {
    pub id: String,
    pub pid: i32,
    pub provider_id: String,
    pub cli_display_name: String,
    pub theme: AgentTheme,
    pub cwd: Option<String>,
    pub project_label: String,
    pub state: AgentState,
    pub status_detail: String,
    pub status_source: String,
    pub last_activity: Option<DateTime<Utc>>,
    pub started_at: Option<DateTime<Utc>>,
    pub launch_args: String,
    pub has_unread: bool,
    pub is_structured_worker: bool,
    pub owner_pid: Option<i32>,
    pub permission_mode: AgentPermissionMode,
    pub model: Option<String>,
    pub cli_session_id: Option<String>,
    pub pending_approval_count: usize,
    pub pending_approval: Option<ApprovalRequest>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentDetailDto {
    pub agent: AgentSummaryDto,
    pub messages: Vec<ChatMessage>,
    pub streaming_text: String,
    pub pending_approvals: Vec<ApprovalRequest>,
    pub current_model: Option<String>,
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StreamDeltaPayload {
    pub pid: i32,
    pub streaming_text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TooltipPayload {
    pub agent: AgentSummaryDto,
    pub abbreviated_cwd: Option<String>,
    pub placement: String,
}

#[derive(Debug, Clone)]
struct HookOverrideEntry {
    event: HookEvent,
    recorded_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
}

pub struct AppState {
    pub worker_registry: Arc<StructuredWorkerRegistry>,
    pub hook_registry: Arc<HookSessionRegistry>,
    pub control_service: Arc<AgentControlService>,
    pub control_server: Mutex<Option<LocalControlServer>>,
    pub external_agents: Arc<Mutex<Vec<AgentInstance>>>,
    hook_overrides: Arc<Mutex<Vec<HookOverrideEntry>>>,
    unread_tracker: Mutex<UnreadStateTracker>,
    active_chat_pid: Mutex<Option<i32>>,
    persisted: Mutex<PersistedUiState>,
    persisted_path: PathBuf,
    dock_user_hidden: Mutex<bool>,
    current_tooltip: Mutex<Option<TooltipPayload>>,
}

impl AppState {
    pub fn new() -> Arc<Self> {
        let state_path = user_home_dir()
            .join(".config")
            .join("agentpet")
            .join("ui-state.json");
        Self::with_state_path(state_path)
    }

    pub fn with_state_path(persisted_path: PathBuf) -> Arc<Self> {
        let worker_registry = Arc::new(StructuredWorkerRegistry::default());
        let hook_registry = Arc::new(HookSessionRegistry::default());
        let external_agents: Arc<Mutex<Vec<AgentInstance>>> = Arc::new(Mutex::new(Vec::new()));
        let hook_overrides: Arc<Mutex<Vec<HookOverrideEntry>>> = Arc::new(Mutex::new(Vec::new()));

        let ext_for_list = Arc::clone(&external_agents);
        let reg_for_list = Arc::clone(&worker_registry);
        let ext_for_term = Arc::clone(&external_agents);
        let hook_for_history = Arc::clone(&hook_registry);

        let mut deps = AgentControlDependencies::with_registry(Arc::clone(&worker_registry));
        deps.list_monitor_agents = Arc::new(move || {
            let mut list = reg_for_list.active_agent_instances();
            let worker_pids: HashSet<i32> = list.iter().map(|a| a.pid).collect();
            let ext = ext_for_list.lock().unwrap();
            for agent in ext.iter() {
                if !worker_pids.contains(&agent.pid) {
                    list.push(agent.clone());
                }
            }
            list
        });
        deps.on_agent_terminated = Arc::new(move |pid| {
            ext_for_term.lock().unwrap().retain(|a| a.pid != pid);
        });
        deps.load_history = Arc::new(move |agent, limit| {
            let explicit_sid = ClaudeAgentProvider::explicit_bound_session_id(&agent.launch_args);
            let binding = hook_for_history.resolve_binding(
                &agent.provider_id,
                Some(agent.pid),
                explicit_sid.as_deref(),
                agent.cwd.as_deref(),
                true,
                Utc::now(),
                3600,
            );
            let transcript = binding.as_ref().and_then(|b| b.transcript_path.as_deref());
            ChatTranscriptReader::load_history(agent, limit, transcript)
        });

        let control_service = Arc::new(AgentControlService::new(
            deps,
            AgentControlConfig::default(),
        ));
        let persisted = PersistedUiState::load(&persisted_path);

        Arc::new(Self {
            worker_registry,
            hook_registry,
            control_service,
            control_server: Mutex::new(None),
            external_agents,
            hook_overrides,
            unread_tracker: Mutex::new(UnreadStateTracker::new()),
            active_chat_pid: Mutex::new(None),
            persisted: Mutex::new(persisted),
            persisted_path,
            dock_user_hidden: Mutex::new(false),
            current_tooltip: Mutex::new(None),
        })
    }

    pub fn record_hook_event(&self, event: HookEvent) {
        let now = Utc::now();
        let ttl = event.ttl_seconds.unwrap_or(45.0).clamp(5.0, 600.0);
        let expires_at = now + ChronoDuration::milliseconds((ttl * 1000.0) as i64);
        let mut overrides = self.hook_overrides.lock().unwrap();
        overrides.retain(|e| e.expires_at > now);
        // Replace existing override matching same pid or (provider, cwd)
        overrides.retain(|e| {
            if let (Some(a), Some(b)) = (e.event.pid, event.pid) {
                return a != b;
            }
            if e.event.pid.is_none()
                && event.pid.is_none()
                && e.event.provider_id == event.provider_id
                && e.event.cwd == event.cwd
            {
                return false;
            }
            true
        });
        overrides.push(HookOverrideEntry {
            event,
            recorded_at: now,
            expires_at,
        });
    }

    /// Scans OS processes for external terminal agents (`claude`, `codex`, `agy`) while excluding
    /// AgentPet's own structured workers, merges hook state overrides, and returns unified summaries.
    pub fn scan_external_agents(&self) -> Vec<AgentSummaryDto> {
        let now = Utc::now();
        let structured_pids: HashSet<i32> = self
            .worker_registry
            .active_snapshots()
            .into_iter()
            .map(|s| s.pid)
            .collect();

        let entries = ProcessScanner::scan(now);
        let mut matched: Vec<(String, agentpet_core::ProcessEntry)> = Vec::new();
        for entry in entries {
            if structured_pids.contains(&entry.pid) {
                continue;
            }
            if ClaudeAgentProvider::matches(&entry) {
                matched.push(("claude".to_string(), entry));
            } else if CodexAgentProvider::matches(&entry) {
                matched.push(("codex".to_string(), entry));
            } else if AgyAgentProvider::matches(&entry) {
                matched.push(("agy".to_string(), entry));
            }
        }

        let pids: Vec<i32> = matched.iter().map(|(_, e)| e.pid).collect();
        let cwds = CwdResolver::resolve_cwds(&pids);

        let active_overrides: Vec<HookOverrideEntry> = {
            let mut list = self.hook_overrides.lock().unwrap();
            list.retain(|e| e.expires_at > now);
            list.clone()
        };

        let mut external_list = Vec::with_capacity(matched.len());
        for (provider_id, entry) in matched {
            let mut cwd = cwds.get(&entry.pid).cloned();
            let explicit_sid = ClaudeAgentProvider::explicit_bound_session_id(&entry.args);
            let hook_binding = self.hook_registry.resolve_binding(
                &provider_id,
                Some(entry.pid),
                explicit_sid.as_deref(),
                cwd.as_deref(),
                true,
                now,
                3600,
            );
            if cwd.is_none() {
                cwd = hook_binding.as_ref().and_then(|b| b.cwd.clone());
            }

            let matched_override = find_matching_override(
                &active_overrides,
                entry.pid,
                &provider_id,
                cwd.as_deref(),
            );

            let (state, status_detail, status_source, last_activity) =
                if let Some(ov) = matched_override {
                    let detail = ov
                        .event
                        .detail
                        .clone()
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or_else(|| default_state_detail(ov.event.state).to_string());
                    (
                        ov.event.state,
                        detail,
                        "hook".to_string(),
                        Some(ov.recorded_at),
                    )
                } else {
                    (
                        AgentState::Idle,
                        "外部終端執行中".to_string(),
                        "process".to_string(),
                        entry.started_at,
                    )
                };

            let project_label = project_label_for_cwd(cwd.as_deref(), entry.pid);
            external_list.push(AgentInstance {
                pid: entry.pid,
                provider_id: provider_id.clone(),
                cli_display_name: cli_display_name(&provider_id),
                theme: AgentTheme::for_provider(&provider_id),
                cwd,
                project_label,
                state,
                status_detail,
                status_source,
                last_activity,
                started_at: entry.started_at,
                launch_args: entry.args,
            });
        }

        *self.external_agents.lock().unwrap() = external_list;
        self.build_agent_summaries()
    }

    pub fn build_agent_summaries(&self) -> Vec<AgentSummaryDto> {
        let now = Utc::now();
        let snapshots = self.worker_registry.active_snapshots();
        let mut by_pid: HashMap<i32, AgentSummaryDto> = HashMap::new();

        for snap in snapshots {
            let instance = snap.to_agent_instance();
            let id = instance.id();
            by_pid.insert(
                instance.pid,
                AgentSummaryDto {
                    id,
                    pid: instance.pid,
                    provider_id: instance.provider_id,
                    cli_display_name: instance.cli_display_name,
                    theme: instance.theme,
                    cwd: instance.cwd,
                    project_label: instance.project_label,
                    state: instance.state,
                    status_detail: instance.status_detail,
                    status_source: instance.status_source,
                    last_activity: instance.last_activity,
                    started_at: instance.started_at,
                    launch_args: instance.launch_args,
                    has_unread: false,
                    is_structured_worker: true,
                    owner_pid: snap.owner_pid,
                    permission_mode: snap.permission_mode,
                    model: snap.model.clone(),
                    cli_session_id: snap.cli_session_id.clone(),
                    pending_approval_count: snap.pending_approval_count(),
                    pending_approval: snap.pending_approval().cloned(),
                },
            );
        }

        {
            let ext = self.external_agents.lock().unwrap();
            for agent in ext.iter() {
                if by_pid.contains_key(&agent.pid) {
                    continue;
                }
                let id = agent.id();
                by_pid.insert(
                    agent.pid,
                    AgentSummaryDto {
                        id,
                        pid: agent.pid,
                        provider_id: agent.provider_id.clone(),
                        cli_display_name: agent.cli_display_name.clone(),
                        theme: agent.theme,
                        cwd: agent.cwd.clone(),
                        project_label: agent.project_label.clone(),
                        state: agent.state,
                        status_detail: agent.status_detail.clone(),
                        status_source: agent.status_source.clone(),
                        last_activity: agent.last_activity,
                        started_at: agent.started_at,
                        launch_args: agent.launch_args.clone(),
                        has_unread: false,
                        is_structured_worker: false,
                        owner_pid: None,
                        permission_mode: AgentPermissionMode::Ask,
                        model: None,
                        cli_session_id: None,
                        pending_approval_count: 0,
                        pending_approval: None,
                    },
                );
            }
        }

        let active_chat_pid = *self.active_chat_pid.lock().unwrap();
        let active_ids: HashSet<String> = by_pid.values().map(|dto| dto.id.clone()).collect();

        let mut list: Vec<AgentSummaryDto> = {
            let mut tracker = self.unread_tracker.lock().unwrap();
            tracker.prune(&active_ids);
            by_pid
                .into_values()
                .map(|mut dto| {
                    let viewing = active_chat_pid == Some(dto.pid);
                    dto.has_unread =
                        tracker.evaluate(&dto.id, dto.state, dto.last_activity, viewing, now);
                    dto
                })
                .collect()
        };

        list.sort_by(|a, b| a.started_at.cmp(&b.started_at).then(a.pid.cmp(&b.pid)));
        list
    }

    pub fn build_agent_detail(&self, pid: i32, max_messages: usize) -> Option<AgentDetailDto> {
        let summaries = self.build_agent_summaries();
        let summary = summaries.into_iter().find(|a| a.pid == pid)?;

        if let Some(snap) = self.worker_registry.snapshot(pid) {
            let mut messages = snap.messages;
            if messages.len() > max_messages {
                let drop_n = messages.len() - max_messages;
                messages.drain(..drop_n);
            }
            return Some(AgentDetailDto {
                current_model: snap.model.clone(),
                session_id: snap.cli_session_id.clone(),
                streaming_text: snap.streaming_text,
                pending_approvals: snap.pending_approvals,
                messages,
                agent: summary,
            });
        }

        let ext_instance = self
            .external_agents
            .lock()
            .unwrap()
            .iter()
            .find(|a| a.pid == pid)
            .cloned()?;
        let explicit_sid = ClaudeAgentProvider::explicit_bound_session_id(&ext_instance.launch_args);
        let binding = self.hook_registry.resolve_binding(
            &ext_instance.provider_id,
            Some(ext_instance.pid),
            explicit_sid.as_deref(),
            ext_instance.cwd.as_deref(),
            true,
            Utc::now(),
            3600,
        );
        let transcript = binding.as_ref().and_then(|b| b.transcript_path.as_deref());
        let history = ChatTranscriptReader::load_history(
            &ext_instance,
            max_messages.clamp(1, 200),
            transcript,
        );
        Some(AgentDetailDto {
            current_model: history.current_model,
            session_id: history.session_id,
            streaming_text: String::new(),
            pending_approvals: Vec::new(),
            messages: history.messages,
            agent: summary,
        })
    }

    pub fn find_agent_instance(&self, pid: i32) -> Option<(AgentInstance, bool)> {
        if let Some(snap) = self.worker_registry.snapshot(pid) {
            if !snap.exited {
                return Some((snap.to_agent_instance(), true));
            }
        }
        let ext = self
            .external_agents
            .lock()
            .unwrap()
            .iter()
            .find(|a| a.pid == pid)
            .cloned();
        ext.map(|a| (a, false))
    }

    pub fn set_active_chat_pid(&self, pid: Option<i32>) {
        *self.active_chat_pid.lock().unwrap() = pid;
        if let Some(p) = pid {
            if let Some((agent, _)) = self.find_agent_instance(p) {
                self.unread_tracker
                    .lock()
                    .unwrap()
                    .mark_as_read(&agent.id(), agent.last_activity, Utc::now());
            }
        }
    }

    pub fn mark_agent_read(&self, agent_id: &str) {
        let now = Utc::now();
        let last_activity = self
            .all_agent_instances()
            .into_iter()
            .find(|a| a.id() == agent_id)
            .and_then(|a| a.last_activity);
        self.unread_tracker
            .lock()
            .unwrap()
            .mark_as_read(agent_id, last_activity, now);
    }

    pub fn mark_all_read(&self) {
        let instances = self.all_agent_instances();
        self.unread_tracker
            .lock()
            .unwrap()
            .mark_all_as_read(&instances, Utc::now());
    }

    fn all_agent_instances(&self) -> Vec<AgentInstance> {
        let mut list = self.worker_registry.active_agent_instances();
        let worker_pids: HashSet<i32> = list.iter().map(|a| a.pid).collect();
        let ext = self.external_agents.lock().unwrap();
        for agent in ext.iter() {
            if !worker_pids.contains(&agent.pid) {
                list.push(agent.clone());
            }
        }
        list
    }

    pub fn ui_preferences(&self) -> UiPreferences {
        self.persisted.lock().unwrap().to_preferences()
    }

    pub fn update_preferences<F>(&self, mutate: F) -> UiPreferences
    where
        F: FnOnce(&mut PersistedUiState),
    {
        let mut guard = self.persisted.lock().unwrap();
        mutate(&mut guard);
        guard.save(&self.persisted_path);
        guard.to_preferences()
    }

    pub fn dock_position(&self) -> Option<(f64, f64)> {
        let guard = self.persisted.lock().unwrap();
        match (guard.dock_x, guard.dock_y) {
            (Some(x), Some(y)) => Some((x, y)),
            _ => None,
        }
    }

    pub fn save_dock_position(&self, x: f64, y: f64) {
        let mut guard = self.persisted.lock().unwrap();
        guard.dock_x = Some(x);
        guard.dock_y = Some(y);
        guard.save(&self.persisted_path);
    }

    pub fn clear_dock_position(&self) {
        let mut guard = self.persisted.lock().unwrap();
        guard.dock_x = None;
        guard.dock_y = None;
        guard.save(&self.persisted_path);
    }

    pub fn recent_folders(&self) -> Vec<String> {
        self.persisted.lock().unwrap().recent_folders.clone()
    }

    pub fn record_recent_folder(&self, folder: &str) {
        let trimmed = folder.trim();
        if trimmed.is_empty() {
            return;
        }
        let mut guard = self.persisted.lock().unwrap();
        guard.recent_folders.retain(|f| f != trimmed);
        guard.recent_folders.insert(0, trimmed.to_string());
        if guard.recent_folders.len() > MAX_RECENT_FOLDERS {
            guard.recent_folders.truncate(MAX_RECENT_FOLDERS);
        }
        guard.save(&self.persisted_path);
    }

    pub fn preferred_ide(&self) -> Option<String> {
        self.persisted.lock().unwrap().preferred_ide.clone()
    }

    pub fn set_preferred_ide(&self, ide_path: Option<String>) {
        let mut guard = self.persisted.lock().unwrap();
        guard.preferred_ide = ide_path
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        guard.save(&self.persisted_path);
    }

    pub fn avatar_override_for(&self, agent_id: &str) -> Option<AvatarOverride> {
        self.persisted
            .lock()
            .unwrap()
            .avatar_overrides
            .get(agent_id)
            .cloned()
    }

    pub fn set_agent_anime_avatar(&self, agent_id: &str, character: &str) -> UiPreferences {
        let mut guard = self.persisted.lock().unwrap();
        if guard.avatar_overrides.len() >= MAX_AVATAR_OVERRIDES
            && !guard.avatar_overrides.contains_key(agent_id)
        {
            guard.avatar_overrides.clear();
        }
        guard.avatar_overrides.insert(
            agent_id.to_string(),
            AvatarOverride::Anime {
                character: character.to_string(),
            },
        );
        guard.save(&self.persisted_path);
        guard.to_preferences()
    }

    pub fn reroll_agent_avatar(&self, agent_id: &str) -> UiPreferences {
        let mut guard = self.persisted.lock().unwrap();
        if guard.avatar_overrides.len() >= MAX_AVATAR_OVERRIDES
            && !guard.avatar_overrides.contains_key(agent_id)
        {
            guard.avatar_overrides.clear();
        }
        let next_nonce = match guard.avatar_overrides.get(agent_id) {
            Some(AvatarOverride::Reroll { nonce }) => nonce.wrapping_add(1),
            _ => {
                // Start from a time-salted nonce so rerolling after an explicit anime override
                // immediately yields a fresh random look.
                let millis = Utc::now().timestamp_millis().unsigned_abs();
                (millis % 100_000).max(1)
            }
        };
        guard.avatar_overrides.insert(
            agent_id.to_string(),
            AvatarOverride::Reroll { nonce: next_nonce },
        );
        guard.save(&self.persisted_path);
        guard.to_preferences()
    }

    pub fn set_tooltip_payload(&self, payload: Option<TooltipPayload>) {
        *self.current_tooltip.lock().unwrap() = payload;
    }

    pub fn tooltip_payload(&self) -> Option<TooltipPayload> {
        self.current_tooltip.lock().unwrap().clone()
    }

    pub fn is_dock_user_hidden(&self) -> bool {
        *self.dock_user_hidden.lock().unwrap()
    }

    pub fn set_dock_user_hidden(&self, hidden: bool) {
        *self.dock_user_hidden.lock().unwrap() = hidden;
    }

    pub fn remove_external_agent(&self, pid: i32) {
        self.external_agents.lock().unwrap().retain(|a| a.pid != pid);
    }
}

pub fn abbreviate_home_path(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let home = user_home_dir().to_string_lossy().into_owned();
    if home.is_empty() {
        return trimmed.to_string();
    }
    let norm_path = trimmed.replace('\\', "/");
    let norm_home = home.replace('\\', "/").trim_end_matches('/').to_string();
    if norm_home.is_empty() {
        return trimmed.to_string();
    }

    let matches_home = if cfg!(target_os = "windows") {
        norm_path.eq_ignore_ascii_case(&norm_home)
            || (norm_path.len() > norm_home.len()
                && norm_path[..norm_home.len()].eq_ignore_ascii_case(&norm_home)
                && norm_path.as_bytes()[norm_home.len()] == b'/')
    } else {
        norm_path == norm_home
            || (norm_path.starts_with(&norm_home)
                && norm_path.as_bytes().get(norm_home.len()) == Some(&b'/'))
    };

    if matches_home {
        let rest = &trimmed[home.trim_end_matches(['/', '\\']).len()..];
        return format!("~{rest}");
    }
    trimmed.to_string()
}

fn find_matching_override<'a>(
    overrides: &'a [HookOverrideEntry],
    pid: i32,
    provider_id: &str,
    cwd: Option<&str>,
) -> Option<&'a HookOverrideEntry> {
    if let Some(exact) = overrides.iter().rev().find(|o| o.event.pid == Some(pid)) {
        return Some(exact);
    }
    if let Some(target_cwd) = cwd.map(normalize_cwd) {
        if let Some(by_cwd) = overrides.iter().rev().find(|o| {
            o.event.pid.is_none()
                && o.event
                    .provider_id
                    .as_deref()
                    .map(|p| p.eq_ignore_ascii_case(provider_id))
                    .unwrap_or(true)
                && o.event
                    .cwd
                    .as_deref()
                    .map(normalize_cwd)
                    .as_deref()
                    == Some(target_cwd.as_str())
        }) {
            return Some(by_cwd);
        }
    }
    None
}

fn normalize_cwd(raw: &str) -> String {
    raw.trim()
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_lowercase()
}

fn default_state_detail(state: AgentState) -> &'static str {
    match state {
        AgentState::Working => "思考回覆中",
        AgentState::Waiting => "等待使用者確認",
        AgentState::Idle => "回合完成，等待輸入",
    }
}
