use crate::models::{
    cli_display_name, project_label_for_cwd, AgentInstance, AgentPermissionMode, AgentState,
    AgentTheme, ApprovalRequest, ChatMessage, ChatRole, ManagedSessionSummary, WorkerEvent,
    WorkerTransportError,
};
use crate::transport::{
    AgentWorkerTransport, AgyAcpTransport, ClaudeStreamJsonTransport, CodexAppServerTransport,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tokio::task::JoinHandle;

const MAX_RETAINED_MESSAGES: usize = 200;

pub type TransportFactory = Arc<
    dyn Fn(&str, Option<&str>, AgentPermissionMode) -> Result<Arc<dyn AgentWorkerTransport>, WorkerTransportError>
        + Send
        + Sync,
>;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StructuredWorkerSnapshot {
    pub pid: i32,
    pub session_id: String,
    pub cli_session_id: Option<String>,
    pub transcript_path: Option<String>,
    pub provider_id: String,
    pub cwd: String,
    pub model: Option<String>,
    pub owner_pid: Option<i32>,
    pub permission_mode: AgentPermissionMode,
    pub started_at: DateTime<Utc>,
    pub state: AgentState,
    pub status_detail: String,
    pub last_activity: DateTime<Utc>,
    pub messages: Vec<ChatMessage>,
    pub streaming_text: String,
    pub pending_approvals: Vec<ApprovalRequest>,
    pub exited: bool,
    pub exit_code: Option<i32>,
}

impl StructuredWorkerSnapshot {
    pub fn id(&self) -> String {
        format!("{}-{}", self.provider_id, self.pid)
    }

    pub fn pending_approval(&self) -> Option<&ApprovalRequest> {
        self.pending_approvals.first()
    }

    pub fn pending_approval_count(&self) -> usize {
        self.pending_approvals.len()
    }

    pub fn is_waiting_approval(&self) -> bool {
        !self.pending_approvals.is_empty() || self.state == AgentState::Waiting
    }

    pub fn to_agent_instance(&self) -> AgentInstance {
        let state = if !self.pending_approvals.is_empty() {
            AgentState::Waiting
        } else {
            self.state
        };
        let status_detail = self
            .pending_approval()
            .map(|p| format!("等待確認：{}", p.title))
            .unwrap_or_else(|| self.status_detail.clone());
        let mut launch_args = format!("{} --structured-transport", self.provider_id);
        if let Some(ref sid) = self.cli_session_id {
            launch_args.push_str(&format!(" --session-id {sid}"));
        }
        AgentInstance {
            pid: self.pid,
            provider_id: self.provider_id.clone(),
            cli_display_name: cli_display_name(&self.provider_id),
            theme: AgentTheme::for_provider(&self.provider_id),
            cwd: Some(self.cwd.clone()),
            project_label: project_label_for_cwd(Some(&self.cwd), self.pid),
            state,
            status_detail,
            status_source: format!("transport-{}", self.provider_id),
            last_activity: Some(self.last_activity),
            started_at: Some(self.started_at),
            launch_args,
        }
    }

    pub fn to_managed_session_summary(&self) -> ManagedSessionSummary {
        ManagedSessionSummary {
            pid: self.pid,
            session_id: self.session_id.clone(),
            provider_id: self.provider_id.clone(),
            directory_path: self.cwd.clone(),
            owner_pid: self.owner_pid,
            cli_session_id: self.cli_session_id.clone(),
        }
    }
}

struct Entry {
    transport: Arc<dyn AgentWorkerTransport>,
    pid: i32,
    session_id: String,
    provider_id: String,
    cwd: String,
    model: Option<String>,
    owner_pid: Option<i32>,
    permission_mode: AgentPermissionMode,
    started_at: DateTime<Utc>,
    cli_session_id: Option<String>,
    transcript_path: Option<String>,
    state: AgentState,
    status_detail: String,
    last_activity: DateTime<Utc>,
    messages: Vec<ChatMessage>,
    streaming_text: String,
    pending_approvals: Vec<ApprovalRequest>,
    exited: bool,
    exit_code: Option<i32>,
    event_task: Option<JoinHandle<()>>,
}

impl Entry {
    fn snapshot(&self) -> StructuredWorkerSnapshot {
        StructuredWorkerSnapshot {
            pid: self.pid,
            session_id: self.session_id.clone(),
            cli_session_id: self
                .cli_session_id
                .clone()
                .or_else(|| self.transport.session_id()),
            transcript_path: self.transcript_path.clone(),
            provider_id: self.provider_id.clone(),
            cwd: self.cwd.clone(),
            model: self.model.clone(),
            owner_pid: self.owner_pid,
            permission_mode: self.permission_mode,
            started_at: self.started_at,
            state: self.state,
            status_detail: self.status_detail.clone(),
            last_activity: self.last_activity,
            messages: self.messages.clone(),
            streaming_text: self.streaming_text.clone(),
            pending_approvals: self.pending_approvals.clone(),
            exited: self.exited,
            exit_code: self.exit_code,
        }
    }

    fn trim_messages(&mut self) {
        if self.messages.len() > MAX_RETAINED_MESSAGES {
            let overflow = self.messages.len() - MAX_RETAINED_MESSAGES;
            self.messages.drain(..overflow);
        }
    }
}

/// Real-time change notifications broadcast by `StructuredWorkerRegistry`.
#[derive(Debug, Clone)]
pub enum RegistryNotification {
    /// Structural state/message/approval/lifecycle change for `pid`.
    Changed { pid: i32 },
    /// Live assistant streaming text update for `pid`.
    StreamDelta { pid: i32, streaming_text: String },
}

/// Manages active structured `AgentWorkerTransport` instances with in-memory transcripts,
/// streaming delta buffers, FIFO parallel approval queues, send failure rollback, and
/// per-manager `owner_pid` tracking.
pub struct StructuredWorkerRegistry {
    entries: Arc<Mutex<HashMap<i32, Entry>>>,
    transport_factory: TransportFactory,
    notifier: tokio::sync::broadcast::Sender<RegistryNotification>,
}

impl Default for StructuredWorkerRegistry {
    fn default() -> Self {
        Self::new(None)
    }
}

impl StructuredWorkerRegistry {
    pub fn new(transport_factory: Option<TransportFactory>) -> Self {
        let factory = transport_factory
            .unwrap_or_else(|| Arc::new(Self::default_transport_factory));
        let (notifier, _) = tokio::sync::broadcast::channel(256);
        Self {
            entries: Arc::new(Mutex::new(HashMap::new())),
            transport_factory: factory,
            notifier,
        }
    }

    pub fn subscribe(&self) -> tokio::sync::broadcast::Receiver<RegistryNotification> {
        self.notifier.subscribe()
    }

    pub fn default_transport_factory(
        provider_id: &str,
        resume_session_id: Option<&str>,
        permission_mode: AgentPermissionMode,
    ) -> Result<Arc<dyn AgentWorkerTransport>, WorkerTransportError> {
        match provider_id.to_lowercase().as_str() {
            "claude" => Ok(Arc::new(ClaudeStreamJsonTransport::new(
                None,
                Vec::new(),
                None,
                resume_session_id.map(|s| s.to_string()),
                permission_mode,
            ))),
            "codex" => Ok(Arc::new(CodexAppServerTransport::new(
                None,
                None,
                resume_session_id.map(|s| s.to_string()),
                permission_mode,
            ))),
            "agy" => Ok(Arc::new(AgyAcpTransport::new(
                None,
                None,
                resume_session_id.map(|s| s.to_string()),
                permission_mode,
            ))),
            other => Err(WorkerTransportError::UnsupportedOperation(format!(
                "Provider '{other}' 尚無對應的結構化 Transport"
            ))),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn spawn(
        &self,
        provider_id: &str,
        directory_path: &str,
        model: Option<&str>,
        initial_prompt: Option<&str>,
        owner_pid: Option<i32>,
        resume_session_id: Option<&str>,
        permission_mode: AgentPermissionMode,
    ) -> Result<StructuredWorkerSnapshot, WorkerTransportError> {
        let normalized_provider = provider_id.trim().to_lowercase();
        // Enforce Human-in-the-Loop for MCP orchestrator workers (`owner_pid.is_some()`),
        // and restrict `Auto` mode to Claude Code (falling back to `Ask` for other providers).
        let effective_mode = if owner_pid.is_some()
            || (permission_mode == AgentPermissionMode::Auto && normalized_provider != "claude")
        {
            AgentPermissionMode::Ask
        } else {
            permission_mode
        };

        let transport =
            (self.transport_factory)(&normalized_provider, resume_session_id, effective_mode)?;
        if effective_mode != AgentPermissionMode::Ask {
            transport.set_permission_mode(effective_mode).await?;
        }

        if let Err(err) = transport.start(directory_path, model, initial_prompt).await {
            let _ = transport.stop(true).await;
            return Err(err);
        }

        let Some(pid) = transport.pid().filter(|&p| p > 1) else {
            let _ = transport.stop(true).await;
            return Err(WorkerTransportError::ProtocolError(
                "無法取得啟動後的 Worker PID".to_string(),
            ));
        };

        let now = Utc::now();
        let mut entry = Entry {
            cli_session_id: transport.session_id(),
            transport: Arc::clone(&transport),
            pid,
            session_id: format!("ap-worker-{pid}"),
            provider_id: normalized_provider,
            cwd: directory_path.to_string(),
            model: model
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string()),
            owner_pid,
            permission_mode: effective_mode,
            started_at: now,
            transcript_path: None,
            state: AgentState::Idle,
            status_detail: "結構化會話就緒".to_string(),
            last_activity: now,
            messages: Vec::new(),
            streaming_text: String::new(),
            pending_approvals: Vec::new(),
            exited: false,
            exit_code: None,
            event_task: None,
        };

        if let Some(prompt) = initial_prompt.map(str::trim).filter(|s| !s.is_empty()) {
            entry.state = AgentState::Working;
            entry.status_detail = "思考回覆中".to_string();
            entry
                .messages
                .push(ChatMessage::new(ChatRole::User, prompt, None, Some(now)));
        }

        let initial_snapshot = entry.snapshot();

        if let Some(mut rx) = transport.take_event_receiver() {
            let entries_ref = Arc::clone(&self.entries);
            let tx_notify = self.notifier.clone();
            let task = tokio::spawn(async move {
                while let Some(event) = rx.recv().await {
                    let is_delta = matches!(event, WorkerEvent::AssistantDelta(_));
                    let maybe_stream_text = {
                        let mut map = entries_ref.lock().unwrap();
                        if let Some(ent) = map.get_mut(&pid) {
                            apply_event(ent, event);
                            if is_delta {
                                Some(ent.streaming_text.clone())
                            } else {
                                None
                            }
                        } else {
                            break;
                        }
                    };
                    if let Some(streaming_text) = maybe_stream_text {
                        let _ = tx_notify.send(RegistryNotification::StreamDelta {
                            pid,
                            streaming_text,
                        });
                    } else {
                        let _ = tx_notify.send(RegistryNotification::Changed { pid });
                    }
                }
                {
                    let mut map = entries_ref.lock().unwrap();
                    if let Some(ent) = map.get_mut(&pid) {
                        if !ent.exited {
                            ent.exited = true;
                            ent.state = AgentState::Idle;
                            ent.status_detail = "會話已結束".to_string();
                            ent.pending_approvals.clear();
                        }
                    }
                }
                let _ = tx_notify.send(RegistryNotification::Changed { pid });
            });
            entry.event_task = Some(task);
        }

        self.entries.lock().unwrap().insert(pid, entry);
        let _ = self.notifier.send(RegistryNotification::Changed { pid });
        Ok(initial_snapshot)
    }

    pub async fn send(&self, pid: i32, prompt: &str) -> Result<(), WorkerTransportError> {
        let trimmed = prompt.trim();
        if trimmed.is_empty() {
            return Ok(());
        }

        let now = Utc::now();
        let user_msg = ChatMessage::new(ChatRole::User, trimmed, None, Some(now));
        let user_msg_id = user_msg.id.clone();

        let (transport, prev_state, prev_detail, prev_streaming, prev_activity) = {
            let mut map = self.entries.lock().unwrap();
            let entry = map
                .get_mut(&pid)
                .filter(|e| !e.exited)
                .ok_or(WorkerTransportError::AlreadyStopped)?;
            let prev = (
                Arc::clone(&entry.transport),
                entry.state,
                entry.status_detail.clone(),
                entry.streaming_text.clone(),
                entry.last_activity,
            );
            entry.messages.push(user_msg);
            entry.trim_messages();
            entry.streaming_text.clear();
            entry.state = AgentState::Working;
            entry.status_detail = "思考回覆中".to_string();
            entry.last_activity = now;
            prev
        };
        let _ = self.notifier.send(RegistryNotification::Changed { pid });

        if let Err(err) = transport.send(trimmed).await {
            {
                let mut map = self.entries.lock().unwrap();
                if let Some(entry) = map.get_mut(&pid) {
                    if let Some(idx) = entry.messages.iter().rposition(|m| m.id == user_msg_id) {
                        entry.messages.remove(idx);
                    }
                    if !entry.exited {
                        if let Some(first) = entry.pending_approvals.first() {
                            entry.state = AgentState::Waiting;
                            entry.status_detail = format!("等待確認：{}", first.title);
                        } else {
                            entry.state = prev_state;
                            entry.status_detail = prev_detail;
                        }
                        if entry.streaming_text.is_empty() {
                            entry.streaming_text = prev_streaming;
                        }
                        entry.last_activity = prev_activity;
                    }
                }
            }
            let _ = self.notifier.send(RegistryNotification::Changed { pid });
            return Err(err);
        }
        Ok(())
    }

    pub async fn respond_approval(
        &self,
        pid: i32,
        request_id: &str,
        allow: bool,
    ) -> Result<(), WorkerTransportError> {
        let (transport, is_interactive) = {
            let map = self.entries.lock().unwrap();
            let entry = map
                .get(&pid)
                .filter(|e| !e.exited)
                .ok_or(WorkerTransportError::AlreadyStopped)?;
            let interactive = entry
                .pending_approvals
                .iter()
                .find(|r| r.id == request_id)
                .map(|r| r.is_interactive)
                .unwrap_or(true);
            (Arc::clone(&entry.transport), interactive)
        };

        transport.respond_approval(request_id, allow).await?;

        {
            let mut map = self.entries.lock().unwrap();
            if let Some(entry) = map.get_mut(&pid) {
                entry.pending_approvals.retain(|r| r.id != request_id);
                if let Some(next_pending) = entry.pending_approvals.first() {
                    entry.state = AgentState::Waiting;
                    entry.status_detail = format!("等待確認：{}", next_pending.title);
                } else if !is_interactive {
                    entry.state = AgentState::Idle;
                    entry.status_detail = "已關閉權限受阻提示".to_string();
                } else {
                    // Keep Working even on deny so callers wait for the real turn completion event.
                    entry.state = AgentState::Working;
                    entry.status_detail = if allow {
                        "已允許，繼續執行中".to_string()
                    } else {
                        "已拒絕，等待 Agent 收尾".to_string()
                    };
                }
                entry.last_activity = Utc::now();
            }
        }
        let _ = self.notifier.send(RegistryNotification::Changed { pid });
        Ok(())
    }

    pub async fn set_permission_mode(
        &self,
        pid: i32,
        mode: AgentPermissionMode,
    ) -> Result<(), WorkerTransportError> {
        let transport = {
            let map = self.entries.lock().unwrap();
            let entry = map
                .get(&pid)
                .filter(|e| !e.exited)
                .ok_or(WorkerTransportError::AlreadyStopped)?;
            if entry.owner_pid.is_some() {
                return Err(WorkerTransportError::UnsupportedOperation(
                    "由 MCP 主管派出的 Worker 必須維持人工確認模式，不可切換自動同意。".to_string(),
                ));
            }
            if mode == AgentPermissionMode::Auto && entry.provider_id != "claude" {
                return Err(WorkerTransportError::UnsupportedOperation(
                    "Auto 模式僅支援 Claude Code。".to_string(),
                ));
            }
            Arc::clone(&entry.transport)
        };

        transport.set_permission_mode(mode).await?;

        {
            let mut map = self.entries.lock().unwrap();
            if let Some(entry) = map.get_mut(&pid) {
                entry.permission_mode = mode;
                if !matches!(mode, AgentPermissionMode::Ask | AgentPermissionMode::Auto) {
                    entry.pending_approvals.retain(|pending| {
                        if !pending.is_interactive {
                            return true;
                        }
                        let tool_lower = pending.tool_name.as_deref().unwrap_or("").to_lowercase();
                        let is_question =
                            tool_lower == "askuserquestion" || tool_lower.contains("question");
                        if is_question {
                            return true;
                        }
                        let should_clear = match mode {
                            AgentPermissionMode::Ask | AgentPermissionMode::Auto => false,
                            AgentPermissionMode::BypassAll => true,
                            AgentPermissionMode::AcceptEdits => {
                                AgentPermissionMode::is_edit_only_tool(pending.tool_name.as_deref())
                            }
                        };
                        !should_clear
                    });
                    if let Some(next_pending) = entry.pending_approvals.first() {
                        entry.state = AgentState::Waiting;
                        entry.status_detail = format!("等待確認：{}", next_pending.title);
                    } else if entry.state == AgentState::Waiting {
                        entry.state = AgentState::Working;
                        entry.status_detail = "已依權限模式自動同意，繼續執行中".to_string();
                    }
                }
                entry.last_activity = Utc::now();
            }
        }
        let _ = self.notifier.send(RegistryNotification::Changed { pid });
        Ok(())
    }

    pub async fn stop(&self, pid: i32, force: bool) -> bool {
        let removed = {
            let mut map = self.entries.lock().unwrap();
            map.remove(&pid)
        };
        let Some(mut entry) = removed else {
            return false;
        };
        if let Some(task) = entry.event_task.take() {
            task.abort();
        }
        let _ = entry.transport.stop(force).await;
        let _ = self.notifier.send(RegistryNotification::Changed { pid });
        true
    }

    pub async fn stop_all(&self, force: bool) {
        let pids: Vec<i32> = self.entries.lock().unwrap().keys().copied().collect();
        for pid in pids {
            let _ = self.stop(pid, force).await;
        }
    }

    pub fn is_structured_worker(&self, pid: i32) -> bool {
        self.entries
            .lock()
            .unwrap()
            .get(&pid)
            .map(|e| !e.exited)
            .unwrap_or(false)
    }

    pub fn snapshot(&self, pid: i32) -> Option<StructuredWorkerSnapshot> {
        self.entries
            .lock()
            .unwrap()
            .get(&pid)
            .map(Entry::snapshot)
    }

    pub fn active_snapshots(&self) -> Vec<StructuredWorkerSnapshot> {
        let mut snaps: Vec<StructuredWorkerSnapshot> = self
            .entries
            .lock()
            .unwrap()
            .values()
            .filter(|e| !e.exited)
            .map(Entry::snapshot)
            .collect();
        snaps.sort_by_key(|s| s.started_at);
        snaps
    }

    pub fn active_session_summaries(&self) -> Vec<ManagedSessionSummary> {
        self.active_snapshots()
            .iter()
            .map(StructuredWorkerSnapshot::to_managed_session_summary)
            .collect()
    }

    pub fn active_agent_instances(&self) -> Vec<AgentInstance> {
        self.active_snapshots()
            .iter()
            .map(StructuredWorkerSnapshot::to_agent_instance)
            .collect()
    }
}

fn apply_event(entry: &mut Entry, event: WorkerEvent) {
    let now = Utc::now();
    entry.last_activity = now;

    match event {
        WorkerEvent::SessionReady {
            session_id,
            transcript_path,
        } => {
            if !session_id.is_empty() {
                entry.cli_session_id = Some(session_id);
            }
            if let Some(tp) = transcript_path.filter(|s| !s.is_empty()) {
                entry.transcript_path = Some(tp);
            }
        }
        WorkerEvent::StateChanged(new_state) => {
            // Never let a stale Idle overwrite Waiting while interactive approvals are still pending.
            if new_state == AgentState::Idle && !entry.pending_approvals.is_empty() {
                return;
            }
            entry.state = new_state;
            match new_state {
                AgentState::Working => {
                    entry.status_detail = "思考回覆中".to_string();
                }
                AgentState::Waiting => {
                    entry.status_detail = entry
                        .pending_approvals
                        .first()
                        .map(|p| format!("等待確認：{}", p.title))
                        .unwrap_or_else(|| "等待確認".to_string());
                }
                AgentState::Idle => {
                    entry.status_detail = "回合完成，等待輸入".to_string();
                }
            }
        }
        WorkerEvent::AssistantDelta(delta) => {
            entry.streaming_text.push_str(&delta);
            if entry.pending_approvals.is_empty() {
                entry.state = AgentState::Working;
                entry.status_detail = "回覆生成中".to_string();
            }
        }
        WorkerEvent::AssistantMessage(text) => {
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                let duplicate = entry
                    .messages
                    .last()
                    .map(|m| m.role == ChatRole::Assistant && m.text == trimmed)
                    .unwrap_or(false);
                if !duplicate {
                    entry.messages.push(ChatMessage::new(
                        ChatRole::Assistant,
                        trimmed,
                        None,
                        Some(now),
                    ));
                    entry.trim_messages();
                }
            }
            entry.streaming_text.clear();
        }
        WorkerEvent::ToolActivity { name, summary } => {
            entry.messages.push(ChatMessage::new(
                ChatRole::Tool,
                summary.clone(),
                Some(name),
                Some(now),
            ));
            entry.trim_messages();
            if entry.pending_approvals.is_empty() {
                entry.state = AgentState::Working;
                entry.status_detail = summary;
            }
        }
        WorkerEvent::ApprovalRequired(req) => {
            if !entry.pending_approvals.iter().any(|r| r.id == req.id) {
                entry.pending_approvals.push(req);
            }
            entry.state = AgentState::Waiting;
            if let Some(first) = entry.pending_approvals.first() {
                entry.status_detail = format!("等待確認：{}", first.title);
            }
        }
        WorkerEvent::TurnCompleted { result } => {
            let final_text = if !result.trim().is_empty() {
                result.trim().to_string()
            } else {
                entry.streaming_text.trim().to_string()
            };
            if !final_text.is_empty() {
                let duplicate = entry
                    .messages
                    .last()
                    .map(|m| m.role == ChatRole::Assistant && m.text == final_text)
                    .unwrap_or(false);
                if !duplicate {
                    entry.messages.push(ChatMessage::new(
                        ChatRole::Assistant,
                        final_text,
                        None,
                        Some(now),
                    ));
                    entry.trim_messages();
                }
            }
            entry.streaming_text.clear();
            if entry.pending_approvals.is_empty() {
                entry.state = AgentState::Idle;
                entry.status_detail = "回合完成，等待輸入".to_string();
            }
        }
        WorkerEvent::Exited { exit_code } => {
            entry.exited = true;
            entry.exit_code = Some(exit_code);
            entry.pending_approvals.clear();
            entry.state = AgentState::Idle;
            entry.status_detail = format!("行程已結束 (exit {exit_code})");
        }
    }
}
