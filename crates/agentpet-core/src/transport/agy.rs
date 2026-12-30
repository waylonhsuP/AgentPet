use crate::models::{
    AgentPermissionMode, AgentState, ApprovalRequest, WorkerEvent, WorkerTransportError,
};
use crate::transport::{resolve_executable, AgentWorkerTransport, JsonRpcId, StdioJsonRpcClient};
use async_trait::async_trait;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use uuid::Uuid;

#[derive(Clone)]
struct PendingAgyPermission {
    rpc_id: JsonRpcId,
    allow_option_id: Option<String>,
    reject_option_id: Option<String>,
    tool_kind: Option<String>,
    tool_title: Option<String>,
}

struct AgyState {
    session_id: Option<String>,
    permission_mode: AgentPermissionMode,
    stopped: bool,
    pending_permissions: HashMap<String, PendingAgyPermission>,
    active_prompt_task: Option<JoinHandle<()>>,
}

/// Structured Agent Client Protocol (ACP) transport wrapping `agy acp` over JSON-RPC 2.0 stdio.
pub struct AgyAcpTransport {
    executable_override: Option<PathBuf>,
    arguments_override: Option<Vec<String>>,
    resume_session_id: Option<String>,
    client: Arc<StdioJsonRpcClient>,
    state: Arc<Mutex<AgyState>>,
    event_tx: mpsc::UnboundedSender<WorkerEvent>,
    event_rx: Mutex<Option<mpsc::UnboundedReceiver<WorkerEvent>>>,
}

impl AgyAcpTransport {
    pub fn new(
        executable_override: Option<PathBuf>,
        arguments_override: Option<Vec<String>>,
        resume_session_id: Option<String>,
        permission_mode: AgentPermissionMode,
    ) -> Self {
        let resume_session_id = resume_session_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let (event_tx, event_rx) = mpsc::unbounded_channel();
        Self {
            executable_override,
            arguments_override,
            resume_session_id,
            client: Arc::new(StdioJsonRpcClient::new()),
            state: Arc::new(Mutex::new(AgyState {
                session_id: None,
                permission_mode,
                stopped: false,
                pending_permissions: HashMap::new(),
                active_prompt_task: None,
            })),
            event_tx,
            event_rx: Mutex::new(Some(event_rx)),
        }
    }

    pub fn should_auto_approve(
        tool_kind: Option<&str>,
        tool_title: Option<&str>,
        mode: AgentPermissionMode,
    ) -> bool {
        match mode {
            AgentPermissionMode::Ask | AgentPermissionMode::Auto => false,
            AgentPermissionMode::AcceptEdits => {
                let kind_lower = tool_kind.unwrap_or("").to_lowercase();
                let title_lower = tool_title.unwrap_or("").to_lowercase();
                for marker in ["delete", "remove", "unlink", "rm "] {
                    if kind_lower.contains(marker) || title_lower.contains(marker) {
                        return false;
                    }
                }
                AgentPermissionMode::is_edit_only_tool(tool_title)
                    || AgentPermissionMode::is_edit_only_tool(tool_kind)
            }
            AgentPermissionMode::BypassAll => true,
        }
    }

    pub fn parse_session_update(params: &Value) -> Vec<WorkerEvent> {
        let update = params
            .get("update")
            .and_then(Value::as_object)
            .or_else(|| params.as_object());
        let Some(u) = update else {
            return Vec::new();
        };
        let kind = u
            .get("sessionUpdate")
            .or_else(|| u.get("type"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_lowercase();

        match kind.as_str() {
            "agent_message_chunk" => {
                if let Some(text) = u
                    .get("content")
                    .and_then(Value::as_object)
                    .and_then(|c| c.get("text"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    return vec![WorkerEvent::AssistantDelta(text.to_string())];
                }
                if let Some(text) = u
                    .get("text")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    return vec![WorkerEvent::AssistantDelta(text.to_string())];
                }
                Vec::new()
            }
            "tool_call" | "tool_call_update" => {
                let name = u
                    .get("title")
                    .or_else(|| u.get("name"))
                    .or_else(|| u.get("kind"))
                    .and_then(Value::as_str)
                    .unwrap_or("Tool")
                    .to_string();
                let status = u.get("status").and_then(Value::as_str).unwrap_or("");
                let summary = if status.is_empty() {
                    name.clone()
                } else {
                    format!("{name} ({status})")
                };
                vec![WorkerEvent::ToolActivity { name, summary }]
            }
            _ => Vec::new(),
        }
    }

    pub fn parse_permission_request(
        params: &Value,
    ) -> (ApprovalRequest, Option<String>, Option<String>) {
        let tool_call = params.get("toolCall").and_then(Value::as_object);
        let tool_id = tool_call
            .and_then(|tc| tc.get("toolCallId").and_then(Value::as_str))
            .map(|s| s.to_string())
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let tool_title = tool_call
            .and_then(|tc| {
                tc.get("title")
                    .or_else(|| tc.get("name"))
                    .and_then(Value::as_str)
            })
            .unwrap_or("工具操作")
            .to_string();
        let kind = tool_call
            .and_then(|tc| tc.get("kind").and_then(Value::as_str))
            .map(|s| s.to_string());

        let mut detail = tool_title.clone();
        if let Some(raw_input) = tool_call
            .and_then(|tc| tc.get("rawInput"))
            .and_then(Value::as_object)
        {
            if let Some(cmd) = raw_input
                .get("command")
                .or_else(|| raw_input.get("cmd"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                detail = format!("{tool_title}: {cmd}");
            } else if let Some(path) = raw_input
                .get("path")
                .or_else(|| raw_input.get("file_path"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                detail = format!("{tool_title}: {path}");
            }
        }

        let mut allow_once: Option<String> = None;
        let mut allow_any: Option<String> = None;
        let mut reject_once: Option<String> = None;
        let mut reject_any: Option<String> = None;

        if let Some(options) = params.get("options").and_then(Value::as_array) {
            for opt in options {
                let Some(o) = opt.as_object() else {
                    continue;
                };
                let Some(opt_id) = o
                    .get("optionId")
                    .or_else(|| o.get("id"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let opt_kind = o
                    .get("kind")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_lowercase();
                let opt_name = o
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_lowercase();

                if opt_kind == "allow_once" {
                    allow_once = Some(opt_id.to_string());
                } else if opt_kind.starts_with("allow") || opt_name.contains("allow") {
                    if allow_any.is_none() {
                        allow_any = Some(opt_id.to_string());
                    }
                } else if opt_kind == "reject_once" {
                    reject_once = Some(opt_id.to_string());
                } else if opt_kind.starts_with("reject")
                    || opt_kind.starts_with("deny")
                    || opt_name.contains("reject")
                    || opt_name.contains("deny")
                {
                    if reject_any.is_none() {
                        reject_any = Some(opt_id.to_string());
                    }
                }
            }
        }

        let request = ApprovalRequest::new(
            tool_id,
            format!("Antigravity 請求權限：{tool_title}"),
            Some(kind.unwrap_or(tool_title)),
            detail,
        );
        (
            request,
            allow_once.or(allow_any),
            reject_once.or(reject_any),
        )
    }
}

impl Drop for AgyAcpTransport {
    fn drop(&mut self) {
        if let Some(task) = self.state.lock().unwrap().active_prompt_task.take() {
            task.abort();
        }
    }
}

#[async_trait]
impl AgentWorkerTransport for AgyAcpTransport {
    fn provider_id(&self) -> &str {
        "agy"
    }

    fn pid(&self) -> Option<i32> {
        self.client.pid()
    }

    fn session_id(&self) -> Option<String> {
        self.state.lock().unwrap().session_id.clone()
    }

    fn take_event_receiver(&self) -> Option<mpsc::UnboundedReceiver<WorkerEvent>> {
        self.event_rx.lock().unwrap().take()
    }

    async fn start(
        &self,
        cwd: &str,
        model: Option<&str>,
        initial_prompt: Option<&str>,
    ) -> Result<(), WorkerTransportError> {
        let exec = self
            .executable_override
            .clone()
            .or_else(|| resolve_executable("agy"))
            .ok_or_else(|| WorkerTransportError::ExecutableNotFound("agy".to_string()))?;

        let args = self
            .arguments_override
            .clone()
            .unwrap_or_else(|| vec!["acp".to_string()]);

        let tx_notif = self.event_tx.clone();
        let on_notification = Arc::new(move |method: String, params: Value| {
            if method != "session/update" {
                return;
            }
            for ev in Self::parse_session_update(&params) {
                let _ = tx_notif.send(ev);
            }
        });

        let state_req = Arc::clone(&self.state);
        let client_req = Arc::clone(&self.client);
        let tx_req = self.event_tx.clone();
        let on_server_request = Arc::new(move |rpc_id: JsonRpcId, method: String, params: Value| {
            if method != "session/request_permission" {
                let c = Arc::clone(&client_req);
                tokio::spawn(async move {
                    let _ = c
                        .send_error_response(
                            &rpc_id,
                            -32601,
                            &format!("Unsupported client method: {method}"),
                        )
                        .await;
                });
                return;
            }

            let (request, allow_option_id, reject_option_id) =
                Self::parse_permission_request(&params);
            let raw_tool_call = params.get("toolCall").and_then(Value::as_object);
            let raw_title = raw_tool_call
                .and_then(|tc| {
                    tc.get("title")
                        .or_else(|| tc.get("name"))
                        .and_then(Value::as_str)
                })
                .map(|s| s.to_string());
            let raw_kind = raw_tool_call
                .and_then(|tc| tc.get("kind").and_then(Value::as_str))
                .map(|s| s.to_string());

            let effective_kind = raw_kind.or_else(|| request.tool_name.clone());
            let mode = state_req.lock().unwrap().permission_mode;

            if Self::should_auto_approve(effective_kind.as_deref(), raw_title.as_deref(), mode) {
                if let Some(ref allow_id) = allow_option_id {
                    let c = Arc::clone(&client_req);
                    let outcome = json!({"outcome": "selected", "optionId": allow_id});
                    tokio::spawn(async move {
                        let _ = c
                            .send_result_response(&rpc_id, json!({"outcome": outcome}))
                            .await;
                    });
                    let _ = tx_req.send(WorkerEvent::ToolActivity {
                        name: request.tool_name.unwrap_or_else(|| "Tool".to_string()),
                        summary: format!("已自動同意 {}", request.detail),
                    });
                    let _ = tx_req.send(WorkerEvent::StateChanged(AgentState::Working));
                    return;
                }
            }

            state_req.lock().unwrap().pending_permissions.insert(
                request.id.clone(),
                PendingAgyPermission {
                    rpc_id,
                    allow_option_id,
                    reject_option_id,
                    tool_kind: effective_kind,
                    tool_title: raw_title,
                },
            );
            let _ = tx_req.send(WorkerEvent::StateChanged(AgentState::Waiting));
            let _ = tx_req.send(WorkerEvent::ApprovalRequired(request));
        });

        let state_exit = Arc::clone(&self.state);
        let tx_exit = self.event_tx.clone();
        let on_exit = Arc::new(move |code: i32| {
            {
                let mut s = state_exit.lock().unwrap();
                s.stopped = true;
                s.pending_permissions.clear();
            }
            let _ = tx_exit.send(WorkerEvent::Exited { exit_code: code });
        });

        self.client
            .start(
                &exec,
                &args,
                cwd,
                Some(on_notification),
                Some(on_server_request),
                Some(on_exit),
            )
            .await?;

        let handshake_result: Result<(), WorkerTransportError> = async {
            let _ = self
                .client
                .send_request(
                    "initialize",
                    json!({
                        "protocolVersion": 1,
                        "clientInfo": {
                            "name": "AgentPet",
                            "version": "1.0.0",
                        },
                        "clientCapabilities": {},
                    }),
                    Duration::from_secs(20),
                )
                .await?;

            let resolved_sid = if let Some(ref resume_id) = self.resume_session_id {
                match self
                    .client
                    .send_request(
                        "session/load",
                        json!({
                            "sessionId": resume_id,
                            "cwd": cwd,
                            "mcpServers": [],
                        }),
                        Duration::from_secs(20),
                    )
                    .await
                {
                    Ok(res) => res
                        .get("sessionId")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                        .map(|s| s.to_string())
                        .unwrap_or_else(|| resume_id.clone()),
                    Err(_) => {
                        let res = self
                            .client
                            .send_request(
                                "session/new",
                                json!({"cwd": cwd, "mcpServers": []}),
                                Duration::from_secs(20),
                            )
                            .await?;
                        res.get("sessionId")
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                            .map(|s| s.to_string())
                            .unwrap_or_else(|| Uuid::new_v4().to_string())
                    }
                }
            } else {
                let res = self
                    .client
                    .send_request(
                        "session/new",
                        json!({"cwd": cwd, "mcpServers": []}),
                        Duration::from_secs(20),
                    )
                    .await?;
                res.get("sessionId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.to_string())
                    .ok_or_else(|| {
                        WorkerTransportError::ProtocolError(
                            "ACP session/new 未回傳 sessionId".to_string(),
                        )
                    })?
            };

            self.state.lock().unwrap().session_id = Some(resolved_sid.clone());

            if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
                let _ = self
                    .client
                    .send_request(
                        "session/set_model",
                        json!({"sessionId": resolved_sid, "modelId": m}),
                        Duration::from_secs(8),
                    )
                    .await;
            }

            let _ = self.event_tx.send(WorkerEvent::SessionReady {
                session_id: resolved_sid,
                transcript_path: None,
            });

            if let Some(prompt) = initial_prompt.map(str::trim).filter(|s| !s.is_empty()) {
                self.send(prompt).await?;
            } else {
                let _ = self.event_tx.send(WorkerEvent::StateChanged(AgentState::Idle));
            }
            Ok(())
        }
        .await;

        if let Err(err) = handshake_result {
            self.client.stop(true).await;
            return Err(err);
        }
        Ok(())
    }

    async fn send(&self, prompt: &str) -> Result<(), WorkerTransportError> {
        let trimmed = prompt.trim().to_string();
        if trimmed.is_empty() {
            return Ok(());
        }
        let sid = self.session_id().ok_or(WorkerTransportError::NotStarted)?;
        if !self.client.is_running() {
            return Err(WorkerTransportError::AlreadyStopped);
        }

        let prior = self.state.lock().unwrap().active_prompt_task.take();
        if let Some(prior_task) = prior {
            // Inform ACP server to cancel in-flight turn before aborting local RPC waiter.
            let _ = self
                .client
                .send_notification("session/cancel", json!({"sessionId": sid}))
                .await;
            prior_task.abort();
        }

        let _ = self
            .event_tx
            .send(WorkerEvent::StateChanged(AgentState::Working));

        let client = Arc::clone(&self.client);
        let state = Arc::clone(&self.state);
        let tx = self.event_tx.clone();
        let task = tokio::spawn(async move {
            match client
                .send_request(
                    "session/prompt",
                    json!({
                        "sessionId": sid,
                        "prompt": [{
                            "type": "text",
                            "text": trimmed,
                        }],
                    }),
                    Duration::ZERO,
                )
                .await
            {
                Ok(res) => {
                    let direct_text = res
                        .get("result")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let _ = tx.send(WorkerEvent::TurnCompleted {
                        result: direct_text,
                    });
                    let _ = tx.send(WorkerEvent::StateChanged(AgentState::Idle));
                }
                Err(err) => {
                    let stopped = state.lock().unwrap().stopped;
                    if !stopped {
                        let _ = tx.send(WorkerEvent::TurnCompleted {
                            result: format!("（ACP 錯誤：{err}）"),
                        });
                        let _ = tx.send(WorkerEvent::StateChanged(AgentState::Idle));
                    }
                }
            }
        });

        let superseded = self.state.lock().unwrap().active_prompt_task.replace(task);
        if let Some(old) = superseded {
            old.abort();
        }
        Ok(())
    }

    async fn respond_approval(
        &self,
        request_id: &str,
        allow: bool,
    ) -> Result<(), WorkerTransportError> {
        let pending = {
            let mut s = self.state.lock().unwrap();
            let item = s
                .pending_permissions
                .get(request_id)
                .cloned()
                .ok_or_else(|| WorkerTransportError::ApprovalNotPending(request_id.to_string()))?;
            if allow && item.allow_option_id.is_none() {
                return Err(WorkerTransportError::ProtocolError(
                    "ACP 權限請求缺少可允許的選項（allow optionId）".to_string(),
                ));
            }
            s.pending_permissions.remove(request_id);
            item
        };

        let outcome = if allow {
            json!({
                "outcome": "selected",
                "optionId": pending.allow_option_id.unwrap(),
            })
        } else if let Some(reject_id) = pending.reject_option_id {
            json!({
                "outcome": "selected",
                "optionId": reject_id,
            })
        } else {
            json!({"outcome": "cancelled"})
        };

        self.client
            .send_result_response(&pending.rpc_id, json!({"outcome": outcome}))
            .await?;
        // Keep Working even on deny so callers wait for the in-flight `session/prompt` turn.
        let _ = self
            .event_tx
            .send(WorkerEvent::StateChanged(AgentState::Working));
        Ok(())
    }

    async fn set_permission_mode(
        &self,
        mode: AgentPermissionMode,
    ) -> Result<(), WorkerTransportError> {
        let auto_approved: Vec<(JsonRpcId, String)> = {
            let mut s = self.state.lock().unwrap();
            s.permission_mode = mode;
            let mut matched = Vec::new();
            let mut keys_to_remove = Vec::new();
            for (key, item) in &s.pending_permissions {
                if Self::should_auto_approve(
                    item.tool_kind.as_deref(),
                    item.tool_title.as_deref(),
                    mode,
                ) {
                    if let Some(ref allow_id) = item.allow_option_id {
                        matched.push((item.rpc_id.clone(), allow_id.clone()));
                        keys_to_remove.push(key.clone());
                    }
                }
            }
            for key in keys_to_remove {
                s.pending_permissions.remove(&key);
            }
            matched
        };

        for (rpc_id, allow_id) in auto_approved {
            let outcome = json!({"outcome": "selected", "optionId": allow_id});
            self.client
                .send_result_response(&rpc_id, json!({"outcome": outcome}))
                .await?;
            let _ = self
                .event_tx
                .send(WorkerEvent::StateChanged(AgentState::Working));
        }
        Ok(())
    }

    async fn stop(&self, force: bool) -> Result<(), WorkerTransportError> {
        let task = {
            let mut s = self.state.lock().unwrap();
            s.stopped = true;
            s.pending_permissions.clear();
            s.active_prompt_task.take()
        };
        if let Some(t) = task {
            t.abort();
        }
        self.client.stop(force).await;
        Ok(())
    }
}
