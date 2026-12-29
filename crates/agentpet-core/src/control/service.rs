use crate::chat::ChatTranscriptReader;
use crate::control::dtos::*;
use crate::detection::ProcessTreeResolver;
use crate::models::{
    expand_tilde, project_label_for_cwd, AgentInstance, AgentPermissionMode, AgentState,
    ApprovalRequest, ChatMessage, ChatRole, ChatSessionHistory, SlashCommandDecision,
    SlashCommandGuard,
};
use crate::transport::{is_process_alive, StructuredWorkerRegistry};
use axum::http::StatusCode;
use chrono::{DateTime, Duration as ChronoDuration, SecondsFormat, Utc};
use serde::Serialize;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const TERMINATED_RETENTION_SECS: i64 = 5;

#[derive(Debug, Clone)]
pub struct AgentControlConfig {
    pub max_workers_per_manager: usize,
    pub wait_poll_interval: Duration,
    pub min_wait_timeout_secs: f64,
    pub max_wait_timeout_secs: f64,
    pub default_wait_timeout_secs: f64,
    pub allowed_providers: HashSet<String>,
}

impl Default for AgentControlConfig {
    fn default() -> Self {
        Self {
            max_workers_per_manager: 6,
            wait_poll_interval: Duration::from_millis(500),
            min_wait_timeout_secs: 5.0,
            max_wait_timeout_secs: 300.0,
            default_wait_timeout_secs: 120.0,
            allowed_providers: ["claude", "codex", "agy"]
                .into_iter()
                .map(String::from)
                .collect(),
        }
    }
}

pub struct AgentControlDependencies {
    pub list_monitor_agents: Arc<dyn Fn() -> Vec<AgentInstance> + Send + Sync>,
    pub trigger_scan: Arc<dyn Fn() + Send + Sync>,
    pub on_agent_terminated: Arc<dyn Fn(i32) + Send + Sync>,
    pub load_history: Arc<dyn Fn(&AgentInstance, usize) -> ChatSessionHistory + Send + Sync>,
    pub is_process_alive: Arc<dyn Fn(i32) -> bool + Send + Sync>,
    pub resolve_ancestors: Arc<dyn Fn(i32) -> Vec<i32> + Send + Sync>,
    pub current_process_pid: Arc<dyn Fn() -> i32 + Send + Sync>,
    pub structured_registry: Arc<StructuredWorkerRegistry>,
}

impl AgentControlDependencies {
    pub fn with_registry(structured_registry: Arc<StructuredWorkerRegistry>) -> Self {
        Self {
            list_monitor_agents: Arc::new(Vec::new),
            trigger_scan: Arc::new(|| {}),
            on_agent_terminated: Arc::new(|_| {}),
            load_history: Arc::new(|agent, limit| {
                ChatTranscriptReader::load_history(agent, limit, None)
            }),
            is_process_alive: Arc::new(is_process_alive),
            resolve_ancestors: Arc::new(|pid| {
                let table = ProcessTreeResolver::capture_table();
                ProcessTreeResolver::ancestors(pid, &table)
                    .into_iter()
                    .map(|n| n.pid)
                    .collect()
            }),
            current_process_pid: Arc::new(|| std::process::id() as i32),
            structured_registry,
        }
    }
}

#[derive(Debug, Clone)]
pub struct ControlResponse {
    pub status: StatusCode,
    pub body: Value,
}

impl ControlResponse {
    pub fn ok<T: Serialize>(value: &T) -> Self {
        Self::json(StatusCode::OK, value)
    }

    pub fn json<T: Serialize>(status: StatusCode, value: &T) -> Self {
        match serde_json::to_value(value) {
            Ok(v) => Self { status, body: v },
            Err(e) => Self::error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "encoding_failed",
                Some(format!("Failed to serialize response: {e}")),
            ),
        }
    }

    pub fn error(status: StatusCode, code: &str, message: Option<String>) -> Self {
        let payload = ErrorPayload {
            ok: false,
            error: code.to_string(),
            message,
        };
        Self {
            status,
            body: serde_json::to_value(&payload).unwrap_or_else(|_| {
                serde_json::json!({"ok": false, "error": code})
            }),
        }
    }
}

/// Local multi-agent orchestration control plane enforcing per-manager 6-worker quotas,
/// cross-manager/manual/external `403` ownership boundaries, `409 waiting_approval`,
/// self/ancestor send protection, and `SlashCommandGuard`.
pub struct AgentControlService {
    pub config: AgentControlConfig,
    deps: AgentControlDependencies,
    recently_terminated: Mutex<HashMap<i32, DateTime<Utc>>>,
}

impl AgentControlService {
    pub fn new(deps: AgentControlDependencies, config: AgentControlConfig) -> Self {
        Self {
            config,
            deps,
            recently_terminated: Mutex::new(HashMap::new()),
        }
    }

    pub fn registry(&self) -> &Arc<StructuredWorkerRegistry> {
        &self.deps.structured_registry
    }

    // MARK: - GET /agents

    pub fn handle_list_agents(&self) -> ControlResponse {
        let agents = self.resolved_agents();
        let items: Vec<AgentDto> = agents
            .into_iter()
            .map(|agent| {
                if let Some(structured) = self.deps.structured_registry.snapshot(agent.pid) {
                    let waiting = structured.is_waiting_approval();
                    let effective_state = if waiting {
                        "waiting_approval".to_string()
                    } else {
                        structured.state.as_str().to_string()
                    };
                    let detail = structured
                        .pending_approval()
                        .map(|p| format!("等待確認：{}", p.title))
                        .unwrap_or_else(|| structured.status_detail.clone());
                    return AgentDto {
                        pid: structured.pid,
                        provider_id: structured.provider_id.clone(),
                        cwd: Some(structured.cwd.clone()),
                        project_label: project_label_for_cwd(Some(&structured.cwd), structured.pid),
                        state: effective_state,
                        status_detail: detail,
                        is_managed_pty: true,
                        is_waiting_approval: waiting,
                        owner_pid: structured.owner_pid,
                        last_activity: Some(format_iso8601(structured.last_activity)),
                        transport_mode: Some("structured".to_string()),
                        pending_approval: structured.pending_approval().cloned(),
                    };
                }

                let waiting_approval = agent.state == AgentState::Waiting
                    && Self::is_approval_status_detail(&agent.status_detail);
                AgentDto {
                    pid: agent.pid,
                    provider_id: agent.provider_id,
                    cwd: agent.cwd,
                    project_label: agent.project_label,
                    state: if waiting_approval {
                        "waiting_approval".to_string()
                    } else {
                        agent.state.as_str().to_string()
                    },
                    status_detail: agent.status_detail,
                    is_managed_pty: false,
                    is_waiting_approval: waiting_approval,
                    owner_pid: None,
                    last_activity: agent.last_activity.map(format_iso8601),
                    transport_mode: Some("external".to_string()),
                    pending_approval: None,
                }
            })
            .collect();

        ControlResponse::ok(&ListAgentsResponse {
            ok: true,
            count: items.len(),
            agents: items,
        })
    }

    // MARK: - POST /agents/spawn

    pub async fn handle_spawn_agent(
        &self,
        body: SpawnRequest,
        header_caller_pid: Option<i32>,
    ) -> ControlResponse {
        let provider_id = body.provider_id.trim().to_lowercase();
        if !self.config.allowed_providers.contains(&provider_id) {
            let mut allowed: Vec<&str> = self
                .config
                .allowed_providers
                .iter()
                .map(String::as_str)
                .collect();
            allowed.sort();
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_provider",
                Some(format!("providerId must be one of: {}", allowed.join(", "))),
            );
        }

        let expanded_dir = expand_tilde(&body.directory_path);
        if expanded_dir.is_empty() || !Path::new(&expanded_dir).is_dir() {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_directory",
                Some("directoryPath does not exist or is not a directory".to_string()),
            );
        }

        let caller_pid = extract_caller_pid(header_caller_pid, body.caller_pid);
        let manager_pid = caller_pid.map(|c| self.resolve_manager_pid(c));

        if let Some(mgr) = manager_pid {
            let count = self
                .deps
                .structured_registry
                .active_session_summaries()
                .into_iter()
                .filter(|s| s.owner_pid == Some(mgr))
                .count();
            if count >= self.config.max_workers_per_manager {
                return ControlResponse::error(
                    StatusCode::TOO_MANY_REQUESTS,
                    "too_many_sessions",
                    Some(format!(
                        "Manager PID {mgr} has reached the maximum of {} concurrent workers. Stop one of your workers before spawning another.",
                        self.config.max_workers_per_manager
                    )),
                );
            }
        }

        let trimmed_prompt = body
            .initial_prompt
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());

        match self
            .deps
            .structured_registry
            .spawn(
                &provider_id,
                &expanded_dir,
                body.model.as_deref(),
                trimmed_prompt,
                manager_pid,
                body.resume_session_id.as_deref(),
                AgentPermissionMode::Ask,
            )
            .await
        {
            Err(err) => ControlResponse::error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "spawn_failed",
                Some(err.to_string()),
            ),
            Ok(snapshot) => {
                self.clear_terminated(snapshot.pid);
                (self.deps.trigger_scan)();
                let waiting = snapshot.is_waiting_approval();
                let state_str = if waiting {
                    "waiting_approval".to_string()
                } else {
                    snapshot.state.as_str().to_string()
                };
                ControlResponse::ok(&SpawnResponse {
                    ok: true,
                    pid: snapshot.pid,
                    session_id: snapshot.session_id.clone(),
                    cli_session_id: snapshot.cli_session_id.clone(),
                    owner_pid: manager_pid,
                    state: state_str,
                    prompt_sent: trimmed_prompt.is_some(),
                    needs_human_approval: waiting.then_some(true),
                    transport_mode: "structured".to_string(),
                    pending_approval: snapshot.pending_approval().cloned(),
                })
            }
        }
    }

    // MARK: - POST /agents/{pid}/send

    pub async fn handle_send_to_agent(
        &self,
        pid: i32,
        body: SendRequest,
        header_caller_pid: Option<i32>,
    ) -> ControlResponse {
        if pid <= 1 {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_pid",
                Some("Invalid target PID".to_string()),
            );
        }
        let trimmed = body.text.trim();
        if trimmed.is_empty() {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "empty_text",
                Some("text must not be empty".to_string()),
            );
        }

        match SlashCommandGuard::evaluate(trimmed) {
            SlashCommandDecision::BlockInteractiveTui { command } => {
                return ControlResponse::error(
                    StatusCode::BAD_REQUEST,
                    "interactive_tui_command_blocked",
                    Some(format!(
                        "Command '{command}' opens a full-screen interactive TUI modal that cannot be controlled via the API."
                    )),
                );
            }
            SlashCommandDecision::RouteToSessionResume { .. } => {
                return ControlResponse::error(
                    StatusCode::BAD_REQUEST,
                    "interactive_tui_command_blocked",
                    Some("Command '/resume' cannot be injected directly into a running worker; use the AgentPet UI session picker or spawn with resumeSessionId instead.".to_string()),
                );
            }
            SlashCommandDecision::Allow | SlashCommandDecision::RouteToModelSwitch { .. } => {}
        }

        if pid == (self.deps.current_process_pid)() {
            return ControlResponse::error(
                StatusCode::FORBIDDEN,
                "cannot_send_to_self",
                Some("Cannot send messages to AgentPet itself".to_string()),
            );
        }
        if let Some(caller_pid) = extract_caller_pid(header_caller_pid, body.caller_pid) {
            if caller_pid == pid || (self.deps.resolve_ancestors)(caller_pid).contains(&pid) {
                return ControlResponse::error(
                    StatusCode::FORBIDDEN,
                    "cannot_send_to_self",
                    Some("Manager agent cannot send messages to itself".to_string()),
                );
            }
        }

        if let Some(snap) = self.deps.structured_registry.snapshot(pid) {
            if !snap.exited {
                if snap.is_waiting_approval() {
                    return ControlResponse::error(
                        StatusCode::CONFLICT,
                        "waiting_approval",
                        Some(format!(
                            "Target agent {pid} is waiting for human approval. Please ask the user to confirm Allow/Deny in AgentPet's desktop UI."
                        )),
                    );
                }
                if let Err(err) = self.deps.structured_registry.send(pid, trimmed).await {
                    return ControlResponse::error(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "send_failed",
                        Some(err.to_string()),
                    );
                }
                (self.deps.trigger_scan)();
                return ControlResponse::ok(&SendResponse {
                    ok: true,
                    pid,
                    channel: format!("structured-{}", snap.provider_id),
                });
            }
        }

        if self.resolved_agents().iter().any(|a| a.pid == pid) {
            return ControlResponse::error(
                StatusCode::CONFLICT,
                "no_live_channel",
                Some(format!(
                    "Target agent {pid} is an external terminal session and cannot receive programmatic messages."
                )),
            );
        }

        ControlResponse::error(
            StatusCode::NOT_FOUND,
            "agent_not_found",
            Some(format!("No active agent found with PID {pid}")),
        )
    }

    // MARK: - GET /agents/{pid}/output

    pub fn handle_read_output(&self, pid: i32, limit_param: Option<usize>) -> ControlResponse {
        if pid <= 1 {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_pid",
                Some("Invalid target PID".to_string()),
            );
        }
        let limit = limit_param.unwrap_or(15).clamp(1, 200);

        if let Some(snap) = self.deps.structured_registry.snapshot(pid) {
            if !snap.exited {
                let mut all_msgs = snap.messages.clone();
                let streaming = snap.streaming_text.trim();
                if !streaming.is_empty() {
                    all_msgs.push(ChatMessage::new(
                        ChatRole::Assistant,
                        streaming,
                        None,
                        Some(snap.last_activity),
                    ));
                }
                let start = all_msgs.len().saturating_sub(limit);
                let dto_msgs: Vec<TranscriptMessageDto> = all_msgs[start..]
                    .iter()
                    .map(|m| TranscriptMessageDto {
                        role: m.role.as_str().to_string(),
                        text: m.text.clone(),
                        tool_name: m.tool_name.clone(),
                        timestamp: m.timestamp.map(format_iso8601),
                    })
                    .collect();
                let effective_state = if snap.is_waiting_approval() {
                    "waiting_approval".to_string()
                } else {
                    snap.state.as_str().to_string()
                };
                return ControlResponse::ok(&AgentOutputResponse {
                    ok: true,
                    pid: snap.pid,
                    provider_id: snap.provider_id.clone(),
                    state: effective_state,
                    session_id: snap
                        .cli_session_id
                        .clone()
                        .or_else(|| Some(snap.session_id.clone())),
                    current_model: snap.model.clone(),
                    messages: dto_msgs,
                    transport_mode: "structured".to_string(),
                    pending_approval: snap.pending_approval().cloned(),
                });
            }
        }

        let Some(agent) = self.resolved_agents().into_iter().find(|a| a.pid == pid) else {
            return ControlResponse::error(
                StatusCode::NOT_FOUND,
                "agent_not_found",
                Some(format!("No active agent found with PID {pid}")),
            );
        };

        let history = (self.deps.load_history)(&agent, limit);
        let start = history.messages.len().saturating_sub(limit);
        let dto_msgs: Vec<TranscriptMessageDto> = history.messages[start..]
            .iter()
            .map(|m| TranscriptMessageDto {
                role: m.role.as_str().to_string(),
                text: m.text.clone(),
                tool_name: m.tool_name.clone(),
                timestamp: m.timestamp.map(format_iso8601),
            })
            .collect();
        let waiting_approval = agent.state == AgentState::Waiting
            && Self::is_approval_status_detail(&agent.status_detail);

        ControlResponse::ok(&AgentOutputResponse {
            ok: true,
            pid: agent.pid,
            provider_id: agent.provider_id,
            state: if waiting_approval {
                "waiting_approval".to_string()
            } else {
                agent.state.as_str().to_string()
            },
            session_id: history.session_id,
            current_model: history.current_model,
            messages: dto_msgs,
            transport_mode: "external".to_string(),
            pending_approval: None,
        })
    }

    // MARK: - POST /agents/wait & POST /agents/{pid}/wait

    pub async fn handle_wait_agents(
        &self,
        body: Option<WaitRequest>,
        path_pid: Option<i32>,
    ) -> ControlResponse {
        let raw_pids: Vec<i32> = if let Some(ref pids) = body.as_ref().and_then(|b| b.pids.clone()) {
            if !pids.is_empty() {
                pids.clone()
            } else if let Some(p) = path_pid {
                vec![p]
            } else {
                Vec::new()
            }
        } else if let Some(p) = path_pid {
            vec![p]
        } else {
            Vec::new()
        };

        let mut target_pids = Vec::new();
        let mut seen = HashSet::new();
        for p in raw_pids {
            if p > 1 && seen.insert(p) {
                target_pids.push(p);
            }
        }
        if target_pids.is_empty() {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "missing_pids",
                Some("At least one valid target PID is required".to_string()),
            );
        }

        let mode = body
            .as_ref()
            .and_then(|b| b.mode.as_deref())
            .unwrap_or("any")
            .trim()
            .to_lowercase();
        if mode != "any" && mode != "all" {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_mode",
                Some("mode must be \"any\" or \"all\"".to_string()),
            );
        }

        let requested_timeout = body
            .as_ref()
            .and_then(|b| b.timeout_seconds)
            .unwrap_or(self.config.default_wait_timeout_secs);
        let clamped_timeout = requested_timeout.clamp(
            self.config.min_wait_timeout_secs,
            self.config.max_wait_timeout_secs,
        );
        let poll_interval = self.config.wait_poll_interval.max(Duration::from_millis(50));

        let start = Instant::now();
        let deadline = start + Duration::from_secs_f64(clamped_timeout);
        let mut evaluations: Vec<WaitEvaluation>;
        let mut condition_met;

        loop {
            let agents_by_pid: HashMap<i32, AgentInstance> = self
                .resolved_agents()
                .into_iter()
                .map(|a| (a.pid, a))
                .collect();
            evaluations = target_pids
                .iter()
                .map(|&pid| self.evaluate_wait_target(pid, agents_by_pid.get(&pid)))
                .collect();

            condition_met = if mode == "any" {
                evaluations.iter().any(|e| e.is_terminal)
            } else {
                evaluations.iter().all(|e| e.is_terminal)
            };

            let now = Instant::now();
            if condition_met || now >= deadline {
                break;
            }
            let remaining = deadline.saturating_duration_since(now);
            tokio::time::sleep(poll_interval.min(remaining)).await;
        }

        let timed_out = !condition_met;
        let elapsed = (start.elapsed().as_secs_f64() * 100.0).round() / 100.0;

        let results: Vec<WaitTargetResultDto> = evaluations
            .into_iter()
            .map(|eval| {
                let final_reason = if eval.is_terminal {
                    eval.reason
                } else if timed_out {
                    "timeout".to_string()
                } else {
                    "in_progress".to_string()
                };
                let last_assistant = eval
                    .agent
                    .as_ref()
                    .and_then(|a| self.last_assistant_excerpt(a, 2000));
                WaitTargetResultDto {
                    pid: eval.pid,
                    provider_id: eval.agent.as_ref().map(|a| a.provider_id.clone()),
                    state: eval.state,
                    reason: final_reason,
                    status_detail: eval.status_detail,
                    is_waiting_approval: eval.is_waiting_approval,
                    last_assistant_message: last_assistant,
                    pending_approval: eval.pending_approval,
                }
            })
            .collect();

        ControlResponse::ok(&WaitResponse {
            ok: true,
            mode,
            timed_out,
            elapsed_seconds: elapsed,
            results,
        })
    }

    // MARK: - DELETE /agents/{pid}

    pub async fn handle_delete_agent(
        &self,
        pid: i32,
        force: bool,
        header_caller_pid: Option<i32>,
    ) -> ControlResponse {
        if pid <= 1 {
            return ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_pid",
                Some("Invalid target PID".to_string()),
            );
        }

        if !self.deps.structured_registry.is_structured_worker(pid) {
            return ControlResponse::error(
                StatusCode::FORBIDDEN,
                "forbidden_unmanaged_pid",
                Some(format!(
                    "Refusing to terminate PID {pid}: only AgentPet-managed workers can be stopped via the control API."
                )),
            );
        }

        if let Some(caller_pid) = extract_caller_pid(header_caller_pid, None) {
            let manager_pid = self.resolve_manager_pid(caller_pid);
            let session = self
                .deps
                .structured_registry
                .active_session_summaries()
                .into_iter()
                .find(|s| s.pid == pid);
            let Some(owner_pid) = session.and_then(|s| s.owner_pid) else {
                return ControlResponse::error(
                    StatusCode::FORBIDDEN,
                    "forbidden_manual_session",
                    Some(format!(
                        "Refusing to terminate PID {pid}: manually launched sessions cannot be stopped via MCP."
                    )),
                );
            };
            if owner_pid != manager_pid {
                return ControlResponse::error(
                    StatusCode::FORBIDDEN,
                    "forbidden_not_owner",
                    Some(format!(
                        "Refusing to terminate PID {pid}: worker belongs to manager PID {owner_pid}, not caller manager PID {manager_pid}."
                    )),
                );
            }
        }

        let terminated = self.deps.structured_registry.stop(pid, force).await;
        if terminated {
            self.mark_terminated(pid);
            (self.deps.on_agent_terminated)(pid);
        }
        (self.deps.trigger_scan)();

        ControlResponse::ok(&DeleteAgentResponse {
            ok: true,
            pid,
            terminated,
        })
    }

    // MARK: - Helpers

    /// Resolves the owning manager agent PID from an MCP subprocess `caller_pid`.
    /// Walks `resolve_ancestors(caller_pid)` upward to find the first matching live agent,
    /// falling back to `caller_pid` itself.
    pub fn resolve_manager_pid(&self, caller_pid: i32) -> i32 {
        let mut known_pids: HashSet<i32> = self.resolved_agents().into_iter().map(|a| a.pid).collect();
        for session in self.deps.structured_registry.active_session_summaries() {
            known_pids.insert(session.pid);
        }
        for ancestor in (self.deps.resolve_ancestors)(caller_pid) {
            if known_pids.contains(&ancestor) {
                return ancestor;
            }
        }
        caller_pid
    }

    pub fn is_approval_status_detail(detail: &str) -> bool {
        let lower = detail.to_lowercase();
        const CUES: &[&str] = &[
            "等待確認",
            "等待權限",
            "等待信任",
            "等待使用者回答",
            "提問",
            "waiting_approval",
            "approval",
            "permission",
            "confirm",
            "folder trust",
            "login",
        ];
        CUES.iter().any(|c| lower.contains(c))
    }

    fn resolved_agents(&self) -> Vec<AgentInstance> {
        let terminated = self.active_terminated_pids();
        let mut list: Vec<AgentInstance> = self
            .deps
            .structured_registry
            .active_snapshots()
            .into_iter()
            .filter(|s| !terminated.contains(&s.pid))
            .map(|s| s.to_agent_instance())
            .collect();
        let mut seen: HashSet<i32> = list.iter().map(|a| a.pid).collect();

        for agent in (self.deps.list_monitor_agents)() {
            if !terminated.contains(&agent.pid) && seen.insert(agent.pid) {
                list.push(agent);
            }
        }

        list.sort_by(|a, b| {
            a.provider_id
                .cmp(&b.provider_id)
                .then_with(|| a.pid.cmp(&b.pid))
        });
        list
    }

    fn evaluate_wait_target(&self, pid: i32, agent: Option<&AgentInstance>) -> WaitEvaluation {
        if let Some(structured) = self.deps.structured_registry.snapshot(pid) {
            let synthetic = agent
                .cloned()
                .unwrap_or_else(|| structured.to_agent_instance());
            if structured.exited {
                return WaitEvaluation {
                    pid,
                    agent: Some(synthetic),
                    state: "exited".to_string(),
                    reason: "exited".to_string(),
                    status_detail: Some(structured.status_detail),
                    is_waiting_approval: false,
                    is_terminal: true,
                    pending_approval: None,
                };
            }
            if structured.is_waiting_approval() {
                return WaitEvaluation {
                    pid,
                    agent: Some(synthetic),
                    state: "waiting_approval".to_string(),
                    reason: "waiting_approval".to_string(),
                    status_detail: Some(
                        structured
                            .pending_approval()
                            .map(|p| format!("等待確認：{}", p.title))
                            .unwrap_or_else(|| structured.status_detail.clone()),
                    ),
                    is_waiting_approval: true,
                    is_terminal: true,
                    pending_approval: structured.pending_approval().cloned(),
                };
            }
            if structured.state == AgentState::Idle {
                return WaitEvaluation {
                    pid,
                    agent: Some(synthetic),
                    state: "idle".to_string(),
                    reason: "completed".to_string(),
                    status_detail: Some(structured.status_detail),
                    is_waiting_approval: false,
                    is_terminal: true,
                    pending_approval: None,
                };
            }
            return WaitEvaluation {
                pid,
                agent: Some(synthetic),
                state: structured.state.as_str().to_string(),
                reason: "in_progress".to_string(),
                status_detail: Some(structured.status_detail),
                is_waiting_approval: false,
                is_terminal: false,
                pending_approval: None,
            };
        }

        if agent.is_none() && !(self.deps.is_process_alive)(pid) {
            return WaitEvaluation {
                pid,
                agent: None,
                state: "exited".to_string(),
                reason: "exited".to_string(),
                status_detail: Some("進程已結束".to_string()),
                is_waiting_approval: false,
                is_terminal: true,
                pending_approval: None,
            };
        }

        let waiting_approval = agent
            .map(|a| a.state == AgentState::Waiting && Self::is_approval_status_detail(&a.status_detail))
            .unwrap_or(false);
        if waiting_approval {
            return WaitEvaluation {
                pid,
                agent: agent.cloned(),
                state: "waiting_approval".to_string(),
                reason: "waiting_approval".to_string(),
                status_detail: Some(
                    agent
                        .map(|a| a.status_detail.clone())
                        .unwrap_or_else(|| "等待使用者確認".to_string()),
                ),
                is_waiting_approval: true,
                is_terminal: true,
                pending_approval: None,
            };
        }

        if agent.map(|a| a.state == AgentState::Idle).unwrap_or(false) {
            return WaitEvaluation {
                pid,
                agent: agent.cloned(),
                state: "idle".to_string(),
                reason: "completed".to_string(),
                status_detail: Some(
                    agent
                        .map(|a| a.status_detail.clone())
                        .unwrap_or_else(|| "回合完成".to_string()),
                ),
                is_waiting_approval: false,
                is_terminal: true,
                pending_approval: None,
            };
        }

        WaitEvaluation {
            pid,
            agent: agent.cloned(),
            state: agent
                .map(|a| a.state.as_str().to_string())
                .unwrap_or_else(|| "working".to_string()),
            reason: "in_progress".to_string(),
            status_detail: agent.map(|a| a.status_detail.clone()),
            is_waiting_approval: false,
            is_terminal: false,
            pending_approval: None,
        }
    }

    fn last_assistant_excerpt(&self, agent: &AgentInstance, max_chars: usize) -> Option<String> {
        if let Some(snap) = self.deps.structured_registry.snapshot(agent.pid) {
            let candidate = snap
                .messages
                .iter()
                .rev()
                .find(|m| m.role == ChatRole::Assistant)
                .map(|m| m.text.as_str())
                .or_else(|| (!snap.streaming_text.is_empty()).then_some(snap.streaming_text.as_str()));
            let raw = candidate?.trim();
            if raw.is_empty() {
                return None;
            }
            return Some(truncate_chars(raw, max_chars));
        }

        let history = (self.deps.load_history)(agent, 20);
        let last = history
            .messages
            .iter()
            .rev()
            .find(|m| m.role == ChatRole::Assistant)?;
        let trimmed = last.text.trim();
        if trimmed.is_empty() {
            return None;
        }
        Some(truncate_chars(trimmed, max_chars))
    }

    fn mark_terminated(&self, pid: i32) {
        self.recently_terminated
            .lock()
            .unwrap()
            .insert(pid, Utc::now());
    }

    fn clear_terminated(&self, pid: i32) {
        self.recently_terminated.lock().unwrap().remove(&pid);
    }

    fn active_terminated_pids(&self) -> HashSet<i32> {
        let cutoff = Utc::now() - ChronoDuration::seconds(TERMINATED_RETENTION_SECS);
        let mut map = self.recently_terminated.lock().unwrap();
        map.retain(|_, ts| *ts >= cutoff);
        map.keys().copied().collect()
    }
}

struct WaitEvaluation {
    pid: i32,
    agent: Option<AgentInstance>,
    state: String,
    reason: String,
    status_detail: Option<String>,
    is_waiting_approval: bool,
    is_terminal: bool,
    pending_approval: Option<ApprovalRequest>,
}

fn extract_caller_pid(header_caller_pid: Option<i32>, body_caller_pid: Option<i32>) -> Option<i32> {
    if let Some(p) = body_caller_pid.filter(|&p| p > 1) {
        return Some(p);
    }
    header_caller_pid.filter(|&p| p > 1)
}

fn format_iso8601(dt: DateTime<Utc>) -> String {
    dt.to_rfc3339_opts(SecondsFormat::Millis, true)
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        text.to_string()
    } else {
        format!("{}…", text.chars().take(max_chars).collect::<String>())
    }
}
