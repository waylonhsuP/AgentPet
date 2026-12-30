use crate::models::{
    AgentPermissionMode, AgentState, ApprovalRequest, WorkerEvent, WorkerTransportError,
};
use crate::transport::{resolve_executable, AgentWorkerTransport, NdjsonSubprocess};
use async_trait::async_trait;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;
use uuid::Uuid;

#[derive(Clone)]
struct PendingControlRequest {
    input: Value,
    tool_name: Option<String>,
}

struct ClaudeState {
    session_id: Option<String>,
    permission_mode: AgentPermissionMode,
    started: bool,
    stopped: bool,
    pending_control_requests: HashMap<String, PendingControlRequest>,
    pending_result_denials: HashMap<String, String>,
}

/// Structured NDJSON transport wrapping
/// `claude -p --input-format stream-json --output-format stream-json --permission-prompt-tool stdio --verbose --include-partial-messages`.
pub struct ClaudeStreamJsonTransport {
    executable_override: Option<PathBuf>,
    extra_arguments: Vec<String>,
    resume_session_id: Option<String>,
    requested_session_id: Option<String>,
    subprocess: Arc<NdjsonSubprocess>,
    state: Arc<Mutex<ClaudeState>>,
    event_tx: mpsc::UnboundedSender<WorkerEvent>,
    event_rx: Mutex<Option<mpsc::UnboundedReceiver<WorkerEvent>>>,
}

impl ClaudeStreamJsonTransport {
    pub fn new(
        executable_override: Option<PathBuf>,
        extra_arguments: Vec<String>,
        session_id: Option<String>,
        resume_session_id: Option<String>,
        permission_mode: AgentPermissionMode,
    ) -> Self {
        let requested_session_id = session_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let resume_session_id = resume_session_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let initial_sid = resume_session_id
            .clone()
            .or_else(|| requested_session_id.clone());

        let (event_tx, event_rx) = mpsc::unbounded_channel();
        Self {
            executable_override,
            extra_arguments,
            resume_session_id,
            requested_session_id,
            subprocess: Arc::new(NdjsonSubprocess::new()),
            state: Arc::new(Mutex::new(ClaudeState {
                session_id: initial_sid,
                permission_mode,
                started: false,
                stopped: false,
                pending_control_requests: HashMap::new(),
                pending_result_denials: HashMap::new(),
            })),
            event_tx,
            event_rx: Mutex::new(Some(event_rx)),
        }
    }

    pub fn build_arguments(
        model: Option<&str>,
        session_id: Option<&str>,
        resume_session_id: Option<&str>,
        permission_mode: AgentPermissionMode,
        extra_arguments: &[String],
    ) -> Vec<String> {
        let mut args = vec![
            "-p".to_string(),
            "--input-format".to_string(),
            "stream-json".to_string(),
            "--output-format".to_string(),
            "stream-json".to_string(),
            "--permission-prompt-tool".to_string(),
            "stdio".to_string(),
            "--verbose".to_string(),
            "--include-partial-messages".to_string(),
        ];

        match permission_mode {
            AgentPermissionMode::Ask => {}
            AgentPermissionMode::AcceptEdits => {
                args.push("--permission-mode".to_string());
                args.push("acceptEdits".to_string());
            }
            AgentPermissionMode::Auto => {
                args.push("--permission-mode".to_string());
                args.push("auto".to_string());
            }
            AgentPermissionMode::BypassAll => {
                args.push("--permission-mode".to_string());
                args.push("bypassPermissions".to_string());
            }
        }

        if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
            args.push("--model".to_string());
            args.push(m.to_string());
        }
        if let Some(resume) = resume_session_id.map(str::trim).filter(|s| !s.is_empty()) {
            args.push("--resume".to_string());
            args.push(resume.to_string());
        } else if let Some(sid) = session_id.map(str::trim).filter(|s| !s.is_empty()) {
            args.push("--session-id".to_string());
            args.push(sid.to_string());
        }

        args.extend(extra_arguments.iter().cloned());
        args
    }

    pub fn should_auto_approve(tool_name: Option<&str>, mode: AgentPermissionMode) -> bool {
        let lower = tool_name.unwrap_or("").to_lowercase();
        if lower == "askuserquestion" || lower.contains("question") {
            return false;
        }
        match mode {
            AgentPermissionMode::Ask | AgentPermissionMode::Auto => false,
            AgentPermissionMode::AcceptEdits => AgentPermissionMode::is_edit_only_tool(tool_name),
            AgentPermissionMode::BypassAll => true,
        }
    }

    /// Pure, fault-tolerant NDJSON parser for Claude Code `stream-json` events.
    pub fn parse_ndjson_line(line: &str) -> (Vec<WorkerEvent>, Option<Value>) {
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            return (Vec::new(), None);
        };
        let Some(obj) = val.as_object() else {
            return (Vec::new(), None);
        };

        let kind = obj
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_lowercase();
        let mut emitted = Vec::new();

        match kind.as_str() {
            "system" | "init" => {
                let subtype = obj
                    .get("subtype")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_lowercase();
                if kind == "init" || subtype == "init" || obj.contains_key("session_id") {
                    if let Some(sid) = first_str(obj, &["session_id", "sessionId"]) {
                        let tp = first_str(obj, &["transcript_path", "transcriptPath"]);
                        emitted.push(WorkerEvent::SessionReady {
                            session_id: sid,
                            transcript_path: tp,
                        });
                    }
                }
                (emitted, None)
            }

            "stream_event" => {
                if let Some(ev) = obj.get("event").and_then(Value::as_object) {
                    let ev_type = ev
                        .get("type")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_lowercase();
                    if ev_type == "content_block_delta" {
                        if let Some(delta) = ev.get("delta").and_then(Value::as_object) {
                            let delta_type = delta
                                .get("type")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_lowercase();
                            if delta_type == "text_delta" {
                                if let Some(text) = delta.get("text").and_then(Value::as_str) {
                                    if !text.is_empty() {
                                        emitted.push(WorkerEvent::AssistantDelta(text.to_string()));
                                    }
                                }
                            }
                        }
                    }
                }
                (emitted, None)
            }

            "assistant" => {
                if let Some(sid) = first_str(obj, &["session_id"]) {
                    let tp = first_str(obj, &["transcript_path"]);
                    emitted.push(WorkerEvent::SessionReady {
                        session_id: sid,
                        transcript_path: tp,
                    });
                }
                let Some(message) = obj.get("message").and_then(Value::as_object) else {
                    return (emitted, None);
                };
                if let Some(content_str) = message.get("content").and_then(Value::as_str) {
                    let trimmed = content_str.trim();
                    if !trimmed.is_empty() {
                        emitted.push(WorkerEvent::AssistantMessage(trimmed.to_string()));
                    }
                } else if let Some(blocks) = message.get("content").and_then(Value::as_array) {
                    let mut text_parts = Vec::new();
                    for block in blocks {
                        let Some(b) = block.as_object() else {
                            continue;
                        };
                        let btype = b
                            .get("type")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_lowercase();
                        if btype == "text" {
                            if let Some(t) = b.get("text").and_then(Value::as_str) {
                                let trimmed = t.trim();
                                if !trimmed.is_empty() {
                                    text_parts.push(trimmed.to_string());
                                }
                            }
                        } else if btype == "tool_use" {
                            let name = b
                                .get("name")
                                .and_then(Value::as_str)
                                .unwrap_or("Tool")
                                .to_string();
                            let summary = summarize_tool_input(&name, b.get("input"));
                            emitted.push(WorkerEvent::ToolActivity { name, summary });
                        }
                    }
                    if !text_parts.is_empty() {
                        emitted.push(WorkerEvent::AssistantMessage(text_parts.join("\n")));
                    }
                }
                (emitted, None)
            }

            "control_request" => {
                let req_id = obj
                    .get("request_id")
                    .and_then(Value::as_str)
                    .map(|s| s.to_string())
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                let request = obj.get("request").and_then(Value::as_object);
                let subtype = request
                    .and_then(|r| r.get("subtype").and_then(Value::as_str))
                    .or_else(|| obj.get("subtype").and_then(Value::as_str))
                    .unwrap_or("")
                    .to_lowercase();

                let is_permission_subtype = subtype == "can_use_tool"
                    || subtype.contains("permission")
                    || subtype.contains("approval")
                    || subtype.contains("elicitation")
                    || subtype.contains("question");
                if !is_permission_subtype {
                    return (Vec::new(), None);
                }

                let tool_name = request.and_then(|r| first_str(r, &["tool_name", "toolName"]));
                let input = request
                    .and_then(|r| r.get("input"))
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                let detail = if let Some(ref tool) = tool_name {
                    summarize_tool_input(tool, Some(&input))
                } else {
                    request
                        .and_then(|r| r.get("message").and_then(Value::as_str))
                        .unwrap_or("Claude 請求權限確認")
                        .to_string()
                };
                let title = tool_name
                    .as_ref()
                    .map(|t| format!("請求執行 {t}"))
                    .unwrap_or_else(|| "等待權限確認".to_string());

                emitted.push(WorkerEvent::StateChanged(AgentState::Waiting));
                emitted.push(WorkerEvent::ApprovalRequired(ApprovalRequest::new(
                    req_id, title, tool_name, detail,
                )));
                (emitted, Some(input))
            }

            "result" => {
                if let Some(sid) = first_str(obj, &["session_id"]) {
                    let tp = first_str(obj, &["transcript_path"]);
                    emitted.push(WorkerEvent::SessionReady {
                        session_id: sid,
                        transcript_path: tp,
                    });
                }
                let result_text = obj
                    .get("result")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("")
                    .to_string();

                if let Some(denials) = obj.get("permission_denials").and_then(Value::as_array) {
                    if !denials.is_empty() {
                        let mut tool_names: Vec<String> = Vec::new();
                        let mut summaries: Vec<String> = Vec::new();
                        let mut first_req_id: Option<String> = None;

                        for denial in denials {
                            let Some(d) = denial.as_object() else {
                                continue;
                            };
                            let tool = first_str(d, &["tool_name", "toolName"])
                                .unwrap_or_else(|| "Tool".to_string());
                            if first_req_id.is_none() {
                                first_req_id = first_str(d, &["tool_use_id"]);
                            }
                            if !tool_names.contains(&tool) {
                                tool_names.push(tool.clone());
                            }
                            summaries.push(summarize_tool_input(&tool, d.get("tool_input")));
                        }

                        let first_tool = tool_names
                            .first()
                            .cloned()
                            .unwrap_or_else(|| "Tool".to_string());
                        let req_id = first_req_id.unwrap_or_else(|| {
                            format!("denial-{}", &Uuid::new_v4().to_string()[..8])
                        });
                        let (title, detail, tool_label) = if summaries.len() <= 1 {
                            (
                                format!("權限受阻（{first_tool}）"),
                                summaries.first().cloned().unwrap_or_else(|| first_tool.clone()),
                                first_tool,
                            )
                        } else {
                            let numbered = summaries
                                .iter()
                                .enumerate()
                                .map(|(idx, s)| format!("{}. {s}", idx + 1))
                                .collect::<Vec<_>>()
                                .join("\n");
                            (
                                format!("權限受阻（{first_tool} 等 {} 項）", summaries.len()),
                                numbered,
                                tool_names.join(", "),
                            )
                        };

                        emitted.push(WorkerEvent::ApprovalRequired(
                            ApprovalRequest::non_interactive(
                                req_id,
                                title,
                                Some(tool_label),
                                detail,
                            ),
                        ));
                        emitted.push(WorkerEvent::StateChanged(AgentState::Waiting));
                        if !result_text.is_empty() {
                            emitted.push(WorkerEvent::TurnCompleted {
                                result: result_text,
                            });
                        }
                        return (emitted, None);
                    }
                }

                emitted.push(WorkerEvent::TurnCompleted {
                    result: result_text,
                });
                emitted.push(WorkerEvent::StateChanged(AgentState::Idle));
                (emitted, None)
            }

            _ => (Vec::new(), None),
        }
    }

    fn build_control_response(request_id: &str, input: &Value, allow: bool) -> Value {
        let decision_body = if allow {
            json!({
                "behavior": "allow",
                "updatedInput": input,
            })
        } else {
            json!({
                "behavior": "deny",
                "message": "User denied the permission request in AgentPet.",
            })
        };
        json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": request_id,
                "response": decision_body,
            }
        })
    }
}

#[async_trait]
impl AgentWorkerTransport for ClaudeStreamJsonTransport {
    fn provider_id(&self) -> &str {
        "claude"
    }

    fn pid(&self) -> Option<i32> {
        self.subprocess.pid()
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
        if cwd.is_empty() || !Path::new(cwd).is_dir() {
            return Err(WorkerTransportError::InvalidDirectory(cwd.to_string()));
        }
        let exec = self
            .executable_override
            .clone()
            .or_else(|| resolve_executable("claude"))
            .ok_or_else(|| WorkerTransportError::ExecutableNotFound("claude".to_string()))?;

        let effective_sid = if self.resume_session_id.is_none() {
            Some(
                self.requested_session_id
                    .clone()
                    .unwrap_or_else(|| Uuid::new_v4().to_string()),
            )
        } else {
            None
        };

        let active_mode = {
            let mut s = self.state.lock().unwrap();
            if s.started {
                return Ok(());
            }
            s.started = true;
            s.stopped = false;
            if let Some(ref sid) = effective_sid {
                if s.session_id.is_none() {
                    s.session_id = Some(sid.clone());
                }
            }
            s.permission_mode
        };

        let args = Self::build_arguments(
            model,
            effective_sid.as_deref(),
            self.resume_session_id.as_deref(),
            active_mode,
            &self.extra_arguments,
        );

        let state_for_line = Arc::clone(&self.state);
        let sub_for_line = Arc::clone(&self.subprocess);
        let tx_for_line = self.event_tx.clone();
        let on_line = Arc::new(move |line: String| {
            let (events, control_input) = Self::parse_ndjson_line(&line);
            if let Some(ref input) = control_input {
                if let Some(approval_req) = events.iter().find_map(|e| match e {
                    WorkerEvent::ApprovalRequired(r) => Some(r.clone()),
                    _ => None,
                }) {
                    let mode = state_for_line.lock().unwrap().permission_mode;
                    if Self::should_auto_approve(approval_req.tool_name.as_deref(), mode) {
                        let payload = Self::build_control_response(&approval_req.id, input, true);
                        let sub = Arc::clone(&sub_for_line);
                        tokio::spawn(async move {
                            let _ = sub.write_json_line(&payload, "claude stdin").await;
                        });
                        let _ = tx_for_line.send(WorkerEvent::ToolActivity {
                            name: approval_req.tool_name.unwrap_or_else(|| "Tool".to_string()),
                            summary: format!("已自動同意 {}", approval_req.detail),
                        });
                        let _ = tx_for_line.send(WorkerEvent::StateChanged(AgentState::Working));
                        return;
                    }
                }
            }

            for event in events {
                if let WorkerEvent::SessionReady { ref session_id, .. } = event {
                    state_for_line.lock().unwrap().session_id = Some(session_id.clone());
                }
                if let WorkerEvent::ApprovalRequired(ref req) = event {
                    let mut s = state_for_line.lock().unwrap();
                    if let Some(ref input) = control_input {
                        s.pending_control_requests.insert(
                            req.id.clone(),
                            PendingControlRequest {
                                input: input.clone(),
                                tool_name: req.tool_name.clone(),
                            },
                        );
                    } else {
                        s.pending_result_denials
                            .insert(req.id.clone(), req.detail.clone());
                    }
                }
                let _ = tx_for_line.send(event);
            }
        });

        let state_for_exit = Arc::clone(&self.state);
        let tx_for_exit = self.event_tx.clone();
        let on_exit = Arc::new(move |code: i32| {
            {
                let mut s = state_for_exit.lock().unwrap();
                s.stopped = true;
                s.pending_control_requests.clear();
                s.pending_result_denials.clear();
            }
            let _ = tx_for_exit.send(WorkerEvent::Exited { exit_code: code });
        });

        if let Err(err) = self
            .subprocess
            .start(&exec, &args, cwd, "claude stream-json", on_line, on_exit)
            .await
        {
            let mut s = self.state.lock().unwrap();
            s.started = false;
            s.stopped = true;
            return Err(err);
        }

        if let Some(prompt) = initial_prompt.map(str::trim).filter(|s| !s.is_empty()) {
            self.send(prompt).await?;
        } else {
            let _ = self.event_tx.send(WorkerEvent::StateChanged(AgentState::Idle));
        }

        Ok(())
    }

    async fn send(&self, prompt: &str) -> Result<(), WorkerTransportError> {
        let trimmed = prompt.trim();
        if trimmed.is_empty() {
            return Ok(());
        }
        let payload = json!({
            "type": "user",
            "message": {
                "role": "user",
                "content": trimmed,
            }
        });
        self.subprocess
            .write_json_line(&payload, "claude stdin")
            .await?;
        let _ = self
            .event_tx
            .send(WorkerEvent::StateChanged(AgentState::Working));
        Ok(())
    }

    async fn respond_approval(
        &self,
        request_id: &str,
        allow: bool,
    ) -> Result<(), WorkerTransportError> {
        let (control_req, result_denial) = {
            let mut s = self.state.lock().unwrap();
            if let Some(req) = s.pending_control_requests.remove(request_id) {
                (Some(req), None)
            } else if let Some(denial) = s.pending_result_denials.remove(request_id) {
                (None, Some(denial))
            } else {
                (None, None)
            }
        };

        if let Some(pending) = control_req {
            let payload = Self::build_control_response(request_id, &pending.input, allow);
            self.subprocess
                .write_json_line(&payload, "claude stdin")
                .await?;
            let _ = self
                .event_tx
                .send(WorkerEvent::StateChanged(AgentState::Working));
            return Ok(());
        }

        if result_denial.is_some() {
            let _ = self.event_tx.send(WorkerEvent::StateChanged(AgentState::Idle));
            return Ok(());
        }

        Err(WorkerTransportError::ApprovalNotPending(
            request_id.to_string(),
        ))
    }

    async fn set_permission_mode(
        &self,
        mode: AgentPermissionMode,
    ) -> Result<(), WorkerTransportError> {
        let (is_active, auto_batch) = {
            let mut s = self.state.lock().unwrap();
            s.permission_mode = mode;
            let running = s.started && !s.stopped && self.subprocess.is_running();
            let keys: Vec<String> = s
                .pending_control_requests
                .iter()
                .filter(|(_, req)| Self::should_auto_approve(req.tool_name.as_deref(), mode))
                .map(|(k, _)| k.clone())
                .collect();
            let mut matched = Vec::with_capacity(keys.len());
            for key in keys {
                if let Some(req) = s.pending_control_requests.remove(&key) {
                    matched.push((key, req));
                }
            }
            (running, matched)
        };

        if !is_active {
            return Ok(());
        }

        let mode_payload = json!({
            "type": "control_request",
            "request_id": format!("perm-mode-{}", &Uuid::new_v4().to_string()[..8]),
            "request": {
                "subtype": "set_permission_mode",
                "mode": mode.claude_permission_mode_value(),
            }
        });
        let _ = self
            .subprocess
            .write_json_line(&mode_payload, "claude stdin")
            .await;

        for (req_id, req) in auto_batch {
            let payload = Self::build_control_response(&req_id, &req.input, true);
            self.subprocess
                .write_json_line(&payload, "claude stdin")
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
            s.pending_control_requests.clear();
            s.pending_result_denials.clear();
        }
        self.subprocess.stop(force).await;
        Ok(())
    }
}

fn first_str(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Option<String> {
    for key in keys {
        if let Some(s) = obj.get(*key).and_then(Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn summarize_tool_input(name: &str, input: Option<&Value>) -> String {
    let Some(obj) = input.and_then(Value::as_object) else {
        return name.to_string();
    };
    if let Some(cmd) = first_str(obj, &["command", "cmd"]) {
        let clean = if cmd.chars().count() > 80 {
            format!("{}…", cmd.chars().take(80).collect::<String>())
        } else {
            cmd
        };
        return format!("{name}: {clean}");
    }
    if let Some(path) = first_str(obj, &["file_path", "path"]) {
        let base = Path::new(&path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(&path);
        return format!("{name}: {base}");
    }
    if let Some(pattern) = first_str(obj, &["pattern"]) {
        return format!("{name}: {pattern}");
    }
    name.to_string()
}
