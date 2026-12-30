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

#[derive(Clone)]
struct PendingCodexApproval {
    rpc_id: JsonRpcId,
    method: String,
}

struct CodexState {
    session_id: Option<String>,
    permission_mode: AgentPermissionMode,
    stopped: bool,
    pending_approvals: HashMap<String, PendingCodexApproval>,
}

/// Structured Codex App Server transport wrapping `codex app-server` V2 JSON-RPC 2.0 over stdio.
pub struct CodexAppServerTransport {
    executable_override: Option<PathBuf>,
    arguments_override: Option<Vec<String>>,
    resume_session_id: Option<String>,
    client: Arc<StdioJsonRpcClient>,
    state: Arc<Mutex<CodexState>>,
    event_tx: mpsc::UnboundedSender<WorkerEvent>,
    event_rx: Mutex<Option<mpsc::UnboundedReceiver<WorkerEvent>>>,
}

impl CodexAppServerTransport {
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
            state: Arc::new(Mutex::new(CodexState {
                session_id: None,
                permission_mode,
                stopped: false,
                pending_approvals: HashMap::new(),
            })),
            event_tx,
            event_rx: Mutex::new(Some(event_rx)),
        }
    }

    pub fn should_auto_approve(method: &str, mode: AgentPermissionMode) -> bool {
        let lower = method.to_lowercase();
        match mode {
            AgentPermissionMode::Ask | AgentPermissionMode::Auto => false,
            AgentPermissionMode::AcceptEdits => {
                lower.contains("filechange") || lower.contains("file_change")
            }
            AgentPermissionMode::BypassAll => lower.contains("approval"),
        }
    }

    pub fn parse_notification(method: &str, params: &Value) -> Vec<WorkerEvent> {
        let lower = method.to_lowercase();
        let Some(obj) = params.as_object() else {
            return Vec::new();
        };

        if lower == "item/agentmessage/delta"
            || lower == "agentmessage/delta"
            || lower == "codex/event/agent_message_delta"
        {
            if let Some(delta) = obj
                .get("delta")
                .or_else(|| obj.get("text"))
                .and_then(Value::as_str)
            {
                if !delta.is_empty() {
                    return vec![WorkerEvent::AssistantDelta(delta.to_string())];
                }
            }
            return Vec::new();
        }

        if lower == "item/started" || lower == "item/completed" {
            let Some(item) = obj.get("item").and_then(Value::as_object) else {
                return Vec::new();
            };
            let item_type = item
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_lowercase();
            if item_type == "agentmessage" || item_type == "agent_message" {
                let text = item
                    .get("text")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if lower == "item/completed" && !text.is_empty() {
                    return vec![WorkerEvent::AssistantMessage(text.to_string())];
                }
                return Vec::new();
            }
            if item_type == "commandexecution" || item_type == "command_execution" {
                let cmd = item
                    .get("command")
                    .and_then(|v| {
                        v.as_str().map(|s| s.to_string()).or_else(|| {
                            v.as_array().map(|arr| {
                                arr.iter()
                                    .filter_map(Value::as_str)
                                    .collect::<Vec<_>>()
                                    .join(" ")
                            })
                        })
                    })
                    .unwrap_or_else(|| "shell".to_string());
                return vec![WorkerEvent::ToolActivity {
                    name: "Bash".to_string(),
                    summary: format!("Bash: {cmd}"),
                }];
            }
            if item_type == "filechange" || item_type == "file_change" {
                let path = item
                    .get("path")
                    .and_then(Value::as_str)
                    .unwrap_or("檔案變更");
                return vec![WorkerEvent::ToolActivity {
                    name: "FileChange".to_string(),
                    summary: format!("FileChange: {path}"),
                }];
            }
            if item_type == "mcptoolcall" || item_type == "mcp_tool_call" {
                let tool = item
                    .get("tool")
                    .or_else(|| item.get("name"))
                    .and_then(Value::as_str)
                    .unwrap_or("MCP")
                    .to_string();
                return vec![WorkerEvent::ToolActivity {
                    name: tool.clone(),
                    summary: tool,
                }];
            }
            return Vec::new();
        }

        if lower == "turn/started" {
            return vec![WorkerEvent::StateChanged(AgentState::Working)];
        }

        if lower == "turn/completed"
            || lower == "turn/failed"
            || lower == "codex/event/task_complete"
        {
            let err_msg = obj
                .get("turn")
                .and_then(Value::as_object)
                .and_then(|t| t.get("error"))
                .and_then(Value::as_object)
                .and_then(|e| e.get("message"))
                .and_then(Value::as_str);
            let direct_text = obj
                .get("result")
                .or_else(|| obj.get("message"))
                .and_then(Value::as_str)
                .or(err_msg)
                .unwrap_or("")
                .to_string();
            return vec![
                WorkerEvent::TurnCompleted {
                    result: direct_text,
                },
                WorkerEvent::StateChanged(AgentState::Idle),
            ];
        }

        Vec::new()
    }

    pub fn parse_approval_request(
        rpc_id: &JsonRpcId,
        method: &str,
        params: &Value,
    ) -> ApprovalRequest {
        let obj = params.as_object();
        let req_id = obj
            .and_then(|o| {
                o.get("itemId")
                    .or_else(|| o.get("callId"))
                    .or_else(|| o.get("requestId"))
                    .and_then(Value::as_str)
            })
            .map(|s| s.to_string())
            .unwrap_or_else(|| format!("codex-approval-{}", rpc_id.id_key()));

        let lower = method.to_lowercase();
        let is_file = lower.contains("file") || lower.contains("patch");
        let tool_name = if is_file { "FileChange" } else { "Command" }.to_string();
        let title = if is_file {
            "Codex 請求修改檔案"
        } else {
            "Codex 請求執行指令"
        }
        .to_string();

        let detail = obj
            .and_then(|o| {
                if let Some(cmd) = o.get("command").and_then(Value::as_str) {
                    if !cmd.is_empty() {
                        return Some(cmd.to_string());
                    }
                }
                if let Some(arr) = o.get("command").and_then(Value::as_array) {
                    let joined = arr
                        .iter()
                        .filter_map(Value::as_str)
                        .collect::<Vec<_>>()
                        .join(" ");
                    if !joined.is_empty() {
                        return Some(joined);
                    }
                }
                o.get("reason")
                    .or_else(|| o.get("message"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.to_string())
            })
            .unwrap_or_else(|| method.to_string());

        ApprovalRequest::new(req_id, title, Some(tool_name), detail)
    }

    fn extract_thread_id(val: &Value) -> Option<String> {
        let obj = val.as_object()?;
        if let Some(id) = obj
            .get("thread")
            .and_then(Value::as_object)
            .and_then(|t| t.get("id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            return Some(id.to_string());
        }
        obj.get("threadId")
            .or_else(|| obj.get("id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
    }
}

#[async_trait]
impl AgentWorkerTransport for CodexAppServerTransport {
    fn provider_id(&self) -> &str {
        "codex"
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
            .or_else(|| resolve_executable("codex"))
            .ok_or_else(|| WorkerTransportError::ExecutableNotFound("codex".to_string()))?;

        let args = self
            .arguments_override
            .clone()
            .unwrap_or_else(|| vec!["app-server".to_string()]);

        let tx_notif = self.event_tx.clone();
        let on_notification = Arc::new(move |method: String, params: Value| {
            for ev in Self::parse_notification(&method, &params) {
                let _ = tx_notif.send(ev);
            }
        });

        let state_req = Arc::clone(&self.state);
        let client_req = Arc::clone(&self.client);
        let tx_req = self.event_tx.clone();
        let on_server_request = Arc::new(move |rpc_id: JsonRpcId, method: String, params: Value| {
            let lower = method.to_lowercase();
            if !lower.contains("approval") {
                let c = Arc::clone(&client_req);
                tokio::spawn(async move {
                    let _ = c
                        .send_error_response(
                            &rpc_id,
                            -32601,
                            &format!("Unsupported client request: {method}"),
                        )
                        .await;
                });
                return;
            }

            let req = Self::parse_approval_request(&rpc_id, &method, &params);
            let mode = state_req.lock().unwrap().permission_mode;
            if Self::should_auto_approve(&method, mode) {
                let c = Arc::clone(&client_req);
                tokio::spawn(async move {
                    let _ = c
                        .send_result_response(&rpc_id, json!({"decision": "accept"}))
                        .await;
                });
                let _ = tx_req.send(WorkerEvent::ToolActivity {
                    name: req.tool_name.unwrap_or_else(|| "Tool".to_string()),
                    summary: format!("已自動同意 {}", req.detail),
                });
                let _ = tx_req.send(WorkerEvent::StateChanged(AgentState::Working));
                return;
            }

            state_req.lock().unwrap().pending_approvals.insert(
                req.id.clone(),
                PendingCodexApproval { rpc_id, method },
            );
            let _ = tx_req.send(WorkerEvent::StateChanged(AgentState::Waiting));
            let _ = tx_req.send(WorkerEvent::ApprovalRequired(req));
        });

        let state_exit = Arc::clone(&self.state);
        let tx_exit = self.event_tx.clone();
        let on_exit = Arc::new(move |code: i32| {
            {
                let mut s = state_exit.lock().unwrap();
                s.stopped = true;
                s.pending_approvals.clear();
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
                        "clientInfo": {
                            "name": "AgentPet",
                            "title": "AgentPet",
                            "version": "1.0.0",
                        }
                    }),
                    Duration::from_secs(20),
                )
                .await?;
            self.client.send_notification("initialized", json!({})).await?;

            let mut thread_params = serde_json::Map::new();
            thread_params.insert("cwd".to_string(), json!(cwd));
            if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
                thread_params.insert("model".to_string(), json!(m));
            }

            let thread_id = if let Some(ref resume_id) = self.resume_session_id {
                let mut resume_params = thread_params.clone();
                resume_params.insert("threadId".to_string(), json!(resume_id));
                match self
                    .client
                    .send_request(
                        "thread/resume",
                        Value::Object(resume_params),
                        Duration::from_secs(20),
                    )
                    .await
                {
                    Ok(res) => Self::extract_thread_id(&res).unwrap_or_else(|| resume_id.clone()),
                    Err(_) => {
                        let res = self
                            .client
                            .send_request(
                                "thread/start",
                                Value::Object(thread_params),
                                Duration::from_secs(20),
                            )
                            .await?;
                        Self::extract_thread_id(&res).ok_or_else(|| {
                            WorkerTransportError::ProtocolError(
                                "codex thread/start 未回傳 thread.id".to_string(),
                            )
                        })?
                    }
                }
            } else {
                let res = self
                    .client
                    .send_request(
                        "thread/start",
                        Value::Object(thread_params),
                        Duration::from_secs(20),
                    )
                    .await?;
                Self::extract_thread_id(&res).ok_or_else(|| {
                    WorkerTransportError::ProtocolError(
                        "codex thread/start 未回傳 thread.id".to_string(),
                    )
                })?
            };

            self.state.lock().unwrap().session_id = Some(thread_id.clone());
            let _ = self.event_tx.send(WorkerEvent::SessionReady {
                session_id: thread_id,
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
        let trimmed = prompt.trim();
        if trimmed.is_empty() {
            return Ok(());
        }
        let sid = self.session_id().ok_or(WorkerTransportError::NotStarted)?;
        if !self.client.is_running() {
            return Err(WorkerTransportError::AlreadyStopped);
        }

        let _ = self
            .event_tx
            .send(WorkerEvent::StateChanged(AgentState::Working));
        let _ = self
            .client
            .send_request(
                "turn/start",
                json!({
                    "threadId": sid,
                    "input": [{
                        "type": "text",
                        "text": trimmed,
                    }],
                }),
                Duration::from_secs(30),
            )
            .await?;
        Ok(())
    }

    async fn respond_approval(
        &self,
        request_id: &str,
        allow: bool,
    ) -> Result<(), WorkerTransportError> {
        let pending = self
            .state
            .lock()
            .unwrap()
            .pending_approvals
            .remove(request_id)
            .ok_or_else(|| WorkerTransportError::ApprovalNotPending(request_id.to_string()))?;

        self.client
            .send_result_response(
                &pending.rpc_id,
                json!({"decision": if allow { "accept" } else { "decline" }}),
            )
            .await?;
        // Keep Working even on deny so callers wait for the real `turn/completed` event.
        let _ = self
            .event_tx
            .send(WorkerEvent::StateChanged(AgentState::Working));
        Ok(())
    }

    async fn set_permission_mode(
        &self,
        mode: AgentPermissionMode,
    ) -> Result<(), WorkerTransportError> {
        let auto_approved: Vec<PendingCodexApproval> = {
            let mut s = self.state.lock().unwrap();
            s.permission_mode = mode;
            let keys: Vec<String> = s
                .pending_approvals
                .iter()
                .filter(|(_, item)| Self::should_auto_approve(&item.method, mode))
                .map(|(k, _)| k.clone())
                .collect();
            keys.into_iter()
                .filter_map(|k| s.pending_approvals.remove(&k))
                .collect()
        };

        for item in auto_approved {
            self.client
                .send_result_response(&item.rpc_id, json!({"decision": "accept"}))
                .await?;
            let _ = self
                .event_tx
                .send(WorkerEvent::StateChanged(AgentState::Working));
        }
        Ok(())
    }

    async fn stop(&self, force: bool) -> Result<(), WorkerTransportError> {
        {
            let mut s = self.state.lock().unwrap();
            s.stopped = true;
            s.pending_approvals.clear();
        }
        self.client.stop(force).await;
        Ok(())
    }
}
