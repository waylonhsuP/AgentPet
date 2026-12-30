use agentpet_core::models::{
    AgentPermissionMode, AgentState, ApprovalRequest, WorkerEvent, WorkerTransportError,
};
use agentpet_core::transport::ndjson_subprocess::{append_and_extract_lines, MAX_STDOUT_BUFFER_BYTES};
use agentpet_core::transport::{
    windows_executable_candidates, AgentWorkerTransport, AgyAcpTransport, StructuredWorkerRegistry,
};
#[cfg(unix)]
use agentpet_core::transport::{
    ClaudeStreamJsonTransport, CodexAppServerTransport, NdjsonSubprocess, StdioJsonRpcClient,
};
use async_trait::async_trait;
#[cfg(unix)]
use serde_json::json;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

#[cfg(unix)]
fn write_executable_script(dir: &std::path::Path, name: &str, body: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(name);
    std::fs::write(&path, body).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

async fn wait_until<F>(timeout: Duration, mut pred: F) -> bool
where
    F: FnMut() -> bool,
{
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if pred() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    pred()
}

struct MockTransport {
    provider: String,
    pid: i32,
    fail_send: bool,
    started: AtomicBool,
    tx: mpsc::UnboundedSender<WorkerEvent>,
    rx: Mutex<Option<mpsc::UnboundedReceiver<WorkerEvent>>>,
    approvals_replied: Arc<Mutex<Vec<(String, bool)>>>,
}

impl MockTransport {
    fn new(provider: &str, pid: i32, fail_send: bool) -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        Self {
            provider: provider.to_string(),
            pid,
            fail_send,
            started: AtomicBool::new(false),
            tx,
            rx: Mutex::new(Some(rx)),
            approvals_replied: Arc::new(Mutex::new(Vec::new())),
        }
    }

    fn emit(&self, ev: WorkerEvent) {
        let _ = self.tx.send(ev);
    }
}

#[async_trait]
impl AgentWorkerTransport for MockTransport {
    fn provider_id(&self) -> &str {
        &self.provider
    }
    fn pid(&self) -> Option<i32> {
        self.started.load(Ordering::SeqCst).then_some(self.pid)
    }
    fn session_id(&self) -> Option<String> {
        Some(format!("sid-{}", self.pid))
    }
    fn take_event_receiver(&self) -> Option<mpsc::UnboundedReceiver<WorkerEvent>> {
        self.rx.lock().unwrap().take()
    }
    async fn start(
        &self,
        _cwd: &str,
        _model: Option<&str>,
        _initial_prompt: Option<&str>,
    ) -> Result<(), WorkerTransportError> {
        self.started.store(true, Ordering::SeqCst);
        Ok(())
    }
    async fn send(&self, _prompt: &str) -> Result<(), WorkerTransportError> {
        if self.fail_send {
            return Err(WorkerTransportError::ProtocolError("simulated broken pipe".into()));
        }
        Ok(())
    }
    async fn respond_approval(
        &self,
        request_id: &str,
        allow: bool,
    ) -> Result<(), WorkerTransportError> {
        self.approvals_replied
            .lock()
            .unwrap()
            .push((request_id.to_string(), allow));
        Ok(())
    }
    async fn stop(&self, _force: bool) -> Result<(), WorkerTransportError> {
        let _ = self.tx.send(WorkerEvent::Exited { exit_code: 0 });
        Ok(())
    }
}

#[test]
fn agy_accept_edits_whitelist_and_ndjson_4mb_buffer_cap() {
    // Destructive file tools MUST NEVER be auto-approved in AcceptEdits.
    assert!(!AgyAcpTransport::should_auto_approve(
        Some("edit"),
        Some("delete_file"),
        AgentPermissionMode::AcceptEdits
    ));
    assert!(!AgyAcpTransport::should_auto_approve(
        Some("delete_file"),
        None,
        AgentPermissionMode::AcceptEdits
    ));
    assert!(!AgyAcpTransport::should_auto_approve(
        Some("file"),
        Some("remove_file"),
        AgentPermissionMode::AcceptEdits
    ));
    assert!(!AgyAcpTransport::should_auto_approve(
        Some("execute"),
        Some("Bash"),
        AgentPermissionMode::AcceptEdits
    ));

    // Explicit non-destructive edit tools ARE auto-approved in AcceptEdits.
    assert!(AgyAcpTransport::should_auto_approve(
        Some("edit"),
        Some("edit_file"),
        AgentPermissionMode::AcceptEdits
    ));
    assert!(AgyAcpTransport::should_auto_approve(
        Some("write"),
        Some("write_file"),
        AgentPermissionMode::AcceptEdits
    ));
    assert!(AgyAcpTransport::should_auto_approve(
        None,
        Some("apply_patch"),
        AgentPermissionMode::AcceptEdits
    ));

    // 4 MiB buffer cap drops runaway unterminated stdout safely without OOM.
    let mut buf = Vec::new();
    let giant = vec![b'x'; MAX_STDOUT_BUFFER_BYTES + 128];
    let lines = append_and_extract_lines(&mut buf, &giant);
    assert!(lines.is_empty());
    assert!(buf.is_empty());
}

#[test]
fn windows_executable_candidates_prioritize_pathext_over_extensionless_shims() {
    // 1. Extensionless CLI names ("claude", "codex", "agy") MUST check .exe/.cmd/.bat/.com
    //    before falling back to bare extensionless npm POSIX shims.
    let cands = windows_executable_candidates("claude", Some(".COM;.EXE;.BAT;.CMD;.PS1"));
    assert_eq!(cands[0], "claude.exe");
    let cmd_idx = cands.iter().position(|c| c == "claude.cmd").unwrap();
    let bat_idx = cands.iter().position(|c| c == "claude.bat").unwrap();
    let com_idx = cands.iter().position(|c| c == "claude.com").unwrap();
    let ps1_idx = cands.iter().position(|c| c == "claude.ps1").unwrap();
    let bare_idx = cands.iter().position(|c| c == "claude").unwrap();
    assert!(cmd_idx < bat_idx);
    assert!(bat_idx < com_idx);
    assert!(com_idx < ps1_idx);
    assert!(ps1_idx < bare_idx);
    assert_eq!(cands.last().map(String::as_str), Some("claude"));

    // 2. Explicit extension names ("wt.exe", "C:\\Tools\\codex.cmd") match directly first.
    assert_eq!(
        windows_executable_candidates("wt.exe", Some(".COM;.EXE;.BAT;.CMD")),
        vec!["wt.exe".to_string()]
    );
    assert_eq!(
        windows_executable_candidates(r"C:\Tools\codex.cmd", None),
        vec![r"C:\Tools\codex.cmd".to_string()]
    );

    // 3. Default PATHEXT when unset still orders .exe -> .cmd -> .bat -> .com -> bare.
    let default_cands = windows_executable_candidates("agy", None);
    assert_eq!(
        default_cands,
        vec!["agy.exe", "agy.cmd", "agy.bat", "agy.com", "agy"]
    );
}

#[tokio::test]
async fn parallel_approval_fifo_queue_and_sequential_reply() {
    let mock = Arc::new(MockTransport::new("claude", 61001, false));
    let mock_for_factory = Arc::clone(&mock);
    let registry = StructuredWorkerRegistry::new(Some(Arc::new(move |_, _, _| {
        Ok(Arc::clone(&mock_for_factory) as Arc<dyn AgentWorkerTransport>)
    })));

    let snap = registry
        .spawn("claude", "/tmp", None, None, None, None, AgentPermissionMode::Ask)
        .await
        .unwrap();
    assert_eq!(snap.pid, 61001);

    let req1 = ApprovalRequest::new("req-1", "Bash #1", Some("Bash".into()), "ls -la");
    let req2 = ApprovalRequest::new("req-2", "Edit #2", Some("Edit".into()), "main.rs");
    mock.emit(WorkerEvent::ApprovalRequired(req1));
    mock.emit(WorkerEvent::ApprovalRequired(req2));
    // Stale Idle must NOT overwrite Waiting while pending approvals exist.
    mock.emit(WorkerEvent::StateChanged(AgentState::Idle));

    assert!(
        wait_until(Duration::from_secs(2), || {
            registry
                .snapshot(61001)
                .map(|s| s.pending_approval_count() == 2)
                .unwrap_or(false)
        })
        .await
    );

    let s1 = registry.snapshot(61001).unwrap();
    assert_eq!(s1.state, AgentState::Waiting);
    assert_eq!(s1.pending_approval().map(|r| r.id.as_str()), Some("req-1"));

    // Replying to #1 advances FIFO head to #2 and stays Waiting.
    registry.respond_approval(61001, "req-1", true).await.unwrap();
    let s2 = registry.snapshot(61001).unwrap();
    assert_eq!(s2.state, AgentState::Waiting);
    assert_eq!(s2.pending_approval_count(), 1);
    assert_eq!(s2.pending_approval().map(|r| r.id.as_str()), Some("req-2"));

    // Replying to #2 (even with deny) empties queue and transitions to Working awaiting turnCompleted.
    registry.respond_approval(61001, "req-2", false).await.unwrap();
    let s3 = registry.snapshot(61001).unwrap();
    assert_eq!(s3.pending_approval_count(), 0);
    assert_eq!(s3.state, AgentState::Working);

    registry.stop(61001, true).await;
}

#[tokio::test]
async fn registry_send_failure_rolls_back_message_and_state() {
    let mock = Arc::new(MockTransport::new("claude", 62001, true));
    let mock_for_factory = Arc::clone(&mock);
    let registry = StructuredWorkerRegistry::new(Some(Arc::new(move |_, _, _| {
        Ok(Arc::clone(&mock_for_factory) as Arc<dyn AgentWorkerTransport>)
    })));

    let _ = registry
        .spawn("claude", "/tmp", None, None, None, None, AgentPermissionMode::Ask)
        .await
        .unwrap();
    let before = registry.snapshot(62001).unwrap();
    assert_eq!(before.state, AgentState::Idle);
    assert!(before.messages.is_empty());

    let err = registry.send(62001, "this will fail").await.unwrap_err();
    assert!(matches!(err, WorkerTransportError::ProtocolError(_)));

    let after = registry.snapshot(62001).unwrap();
    assert_eq!(after.state, AgentState::Idle);
    assert!(after.messages.is_empty());
    registry.stop(62001, true).await;
}

#[cfg(unix)]
#[tokio::test]
async fn claude_stream_json_mock_subprocess_end_to_end_and_permission_denials() {
    let dir = tempfile::tempdir().unwrap();
    let log_file = dir.path().join("received.log");
    let script = write_executable_script(
        dir.path(),
        "mock-claude.sh",
        &format!(
            r#"#!/bin/sh
printf '{{"type":"system","subtype":"init","session_id":"mock-claude-sid"}}\n'
while IFS= read -r line; do
  printf '%s\n' "$line" >> '{log}'
  case "$line" in
    *'"type":"user"'*)
      # Non-permission control_request MUST be ignored by parser.
      printf '{{"type":"control_request","request_id":"hook-ignored","request":{{"subtype":"hook_callback","tool_name":"Bash"}}}}\n'
      printf '{{"type":"stream_event","event":{{"type":"content_block_delta","delta":{{"type":"text_delta","text":"Working... "}}}}}}\n'
      printf '{{"type":"control_request","request_id":"req-bash-1","request":{{"subtype":"can_use_tool","tool_name":"Bash","input":{{"command":"cargo test"}}}}}}\n'
      ;;
    *'"type":"control_response"'*)
      printf '{{"type":"result","subtype":"success","result":"CLAUDE-E2E-OK","session_id":"mock-claude-sid"}}\n'
      ;;
  esac
done
"#,
            log = log_file.display()
        ),
    );

    let script_clone = script.clone();
    let registry = StructuredWorkerRegistry::new(Some(Arc::new(move |_, _, mode| {
        Ok(Arc::new(ClaudeStreamJsonTransport::new(
            Some(script_clone.clone()),
            Vec::new(),
            None,
            None,
            mode,
        )))
    })));

    let snap = registry
        .spawn(
            "claude",
            dir.path().to_str().unwrap(),
            Some("sonnet"),
            Some("Run tests"),
            None,
            None,
            AgentPermissionMode::Ask,
        )
        .await
        .unwrap();

    // Wait for can_use_tool approval (hook_callback must NOT appear).
    assert!(
        wait_until(Duration::from_secs(3), || {
            registry
                .snapshot(snap.pid)
                .and_then(|s| s.pending_approval().map(|r| r.id == "req-bash-1"))
                .unwrap_or(false)
        })
        .await
    );
    let mid = registry.snapshot(snap.pid).unwrap();
    assert_eq!(mid.pending_approval_count(), 1);
    assert_eq!(mid.cli_session_id.as_deref(), Some("mock-claude-sid"));

    // Allow approval -> must send updatedInput back to Claude stdin and reach idle with CLAUDE-E2E-OK.
    registry
        .respond_approval(snap.pid, "req-bash-1", true)
        .await
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(3), || {
            registry
                .snapshot(snap.pid)
                .map(|s| {
                    s.state == AgentState::Idle
                        && s.messages.iter().any(|m| m.text.contains("CLAUDE-E2E-OK"))
                })
                .unwrap_or(false)
        })
        .await
    );

    let stdin_log = std::fs::read_to_string(&log_file).unwrap();
    assert!(stdin_log.contains("\"updatedInput\""));
    assert!(stdin_log.contains("\"command\":\"cargo test\""));

    registry.stop(snap.pid, false).await;

    // Also verify multi-item permission_denials parsing & non-interactive dismissal.
    let denial_line = r#"{"type":"result","subtype":"success","session_id":"d1","result":"Blocked","permission_denials":[{"tool_name":"Bash","tool_use_id":"den-1","tool_input":{"command":"rm -rf /tmp/x"}},{"tool_name":"Edit","tool_use_id":"den-2","tool_input":{"file_path":"/tmp/a.rs"}}]}"#;
    let (events, ctrl_input) = ClaudeStreamJsonTransport::parse_ndjson_line(denial_line);
    assert!(ctrl_input.is_none());
    let req = events
        .iter()
        .find_map(|e| match e {
            WorkerEvent::ApprovalRequired(r) => Some(r),
            _ => None,
        })
        .unwrap();
    assert!(!req.is_interactive);
    assert_eq!(req.id, "den-1");
    assert!(req.detail.contains("1. Bash: rm -rf /tmp/x"));
    assert!(req.detail.contains("2. Edit: a.rs"));
}

#[cfg(unix)]
#[tokio::test]
async fn codex_and_agy_jsonrpc_end_to_end_and_missing_allow_option_error() {
    let dir = tempfile::tempdir().unwrap();

    // 1. Codex mock app-server
    let codex_script = write_executable_script(
        dir.path(),
        "mock-codex.sh",
        r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"userAgent":"codex"}}\n'
      ;;
    *'"method":"thread/start"'*)
      printf '{"jsonrpc":"2.0","id":2,"result":{"thread":{"id":"codex-thr-1"}}}\n'
      ;;
    *'"method":"turn/start"'*)
      printf '{"jsonrpc":"2.0","id":3,"result":{"turn":{"id":"turn-1"}}}\n'
      printf '{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"delta":"Codex reply"}}\n'
      printf '{"jsonrpc":"2.0","id":99,"method":"item/commandExecution/requestApproval","params":{"itemId":"cmd-1","command":"git status"}}\n'
      ;;
    *'"id":99'*)
      printf '{"jsonrpc":"2.0","method":"turn/completed","params":{"result":"CODEX-DONE"}}\n'
      ;;
  esac
done
"#,
    );

    let codex_path = codex_script.clone();
    let codex_reg = StructuredWorkerRegistry::new(Some(Arc::new(move |_, _, mode| {
        Ok(Arc::new(CodexAppServerTransport::new(
            Some(codex_path.clone()),
            Some(Vec::new()),
            None,
            mode,
        )))
    })));
    let csnap = codex_reg
        .spawn(
            "codex",
            dir.path().to_str().unwrap(),
            Some("gpt-5.4"),
            Some("Check git"),
            None,
            None,
            AgentPermissionMode::Ask,
        )
        .await
        .unwrap();
    assert_eq!(csnap.cli_session_id.as_deref(), Some("codex-thr-1"));

    assert!(
        wait_until(Duration::from_secs(3), || {
            codex_reg
                .snapshot(csnap.pid)
                .and_then(|s| s.pending_approval().map(|r| r.id == "cmd-1"))
                .unwrap_or(false)
        })
        .await
    );
    codex_reg
        .respond_approval(csnap.pid, "cmd-1", true)
        .await
        .unwrap();
    assert!(
        wait_until(Duration::from_secs(3), || {
            codex_reg
                .snapshot(csnap.pid)
                .map(|s| {
                    s.state == AgentState::Idle
                        && s.messages.iter().any(|m| m.text.contains("CODEX-DONE"))
                })
                .unwrap_or(false)
        })
        .await
    );
    codex_reg.stop(csnap.pid, false).await;

    // 2. Agy mock ACP server where permission request has NO allow option -> allow=true MUST error and stay Waiting.
    let agy_script = write_executable_script(
        dir.path(),
        "mock-agy.sh",
        r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}\n'
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-sess-1"}}\n'
      ;;
    *'"method":"session/prompt"'*)
      printf '{"jsonrpc":"2.0","id":77,"method":"session/request_permission","params":{"toolCall":{"toolCallId":"tc-no-allow","title":"Shell","kind":"execute"},"options":[{"optionId":"opt-reject","kind":"reject_once"}]}}\n'
      ;;
    *'"id":77'*)
      printf '{"jsonrpc":"2.0","id":3,"result":{"result":"AGY-DENIED-DONE"}}\n'
      ;;
  esac
done
"#,
    );

    let agy_path = agy_script.clone();
    let agy_reg = StructuredWorkerRegistry::new(Some(Arc::new(move |_, _, mode| {
        Ok(Arc::new(AgyAcpTransport::new(
            Some(agy_path.clone()),
            Some(Vec::new()),
            None,
            mode,
        )))
    })));
    let asnap = agy_reg
        .spawn(
            "agy",
            dir.path().to_str().unwrap(),
            None,
            Some("Run shell"),
            None,
            None,
            AgentPermissionMode::Ask,
        )
        .await
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(3), || {
            agy_reg
                .snapshot(asnap.pid)
                .and_then(|s| s.pending_approval().map(|r| r.id == "tc-no-allow"))
                .unwrap_or(false)
        })
        .await
    );

    // Trying to allow when server provided NO allowOptionId MUST throw ProtocolError and keep Waiting!
    let allow_err = agy_reg
        .respond_approval(asnap.pid, "tc-no-allow", true)
        .await
        .unwrap_err();
    assert!(matches!(allow_err, WorkerTransportError::ProtocolError(_)));
    let still_waiting = agy_reg.snapshot(asnap.pid).unwrap();
    assert_eq!(still_waiting.state, AgentState::Waiting);
    assert_eq!(still_waiting.pending_approval_count(), 1);

    // Denying succeeds cleanly and completes turn.
    agy_reg
        .respond_approval(asnap.pid, "tc-no-allow", false)
        .await
        .unwrap();
    assert!(
        wait_until(Duration::from_secs(3), || {
            agy_reg
                .snapshot(asnap.pid)
                .map(|s| s.state == AgentState::Idle)
                .unwrap_or(false)
        })
        .await
    );
    agy_reg.stop(asnap.pid, false).await;
}

#[cfg(unix)]
#[tokio::test]
async fn tail_stdout_drain_before_exit_and_jsonrpc_cancellation_cleanup() {
    let dir = tempfile::tempdir().unwrap();

    // 1. Subprocess writes final line WITHOUT trailing newline and exits immediately -> must NOT be lost!
    let tail_script = write_executable_script(
        dir.path(),
        "tail-exit.sh",
        "#!/bin/sh\nprintf '{\"line\":1}\\n{\"line\":2,\"tail\":true}'\nexit 0\n",
    );
    let sub = NdjsonSubprocess::new();
    let lines = Arc::new(Mutex::new(Vec::<String>::new()));
    let exited = Arc::new(AtomicBool::new(false));
    let lines_cb = Arc::clone(&lines);
    let exited_cb = Arc::clone(&exited);

    sub.start(
        &tail_script,
        &[],
        dir.path().to_str().unwrap(),
        "tail-test",
        Arc::new(move |l| lines_cb.lock().unwrap().push(l)),
        Arc::new(move |_| exited_cb.store(true, Ordering::SeqCst)),
    )
    .await
    .unwrap();

    assert!(wait_until(Duration::from_secs(2), || exited.load(Ordering::SeqCst)).await);
    let captured = lines.lock().unwrap().clone();
    assert_eq!(captured.len(), 2);
    assert!(captured[1].contains("\"tail\":true"));

    // 2. StdioJsonRpcClient::send_request cancellation immediately cleans up pending request entry.
    let hang_script = write_executable_script(
        dir.path(),
        "hang-rpc.sh",
        "#!/bin/sh\nwhile IFS= read -r _line; do sleep 30; done\n",
    );
    let client = Arc::new(StdioJsonRpcClient::new());
    client
        .start(&hang_script, &[], dir.path().to_str().unwrap(), None, None, None)
        .await
        .unwrap();

    let client_for_task = Arc::clone(&client);
    let task = tokio::spawn(async move {
        let _ = client_for_task
            .send_request("session/prompt", json!({"prompt": "forever"}), Duration::ZERO)
            .await;
    });

    assert!(wait_until(Duration::from_secs(2), || client.pending_request_count() == 1).await);
    task.abort();
    let _ = task.await;
    assert_eq!(client.pending_request_count(), 0);
    client.stop(true).await;
}

#[cfg(unix)]
#[tokio::test]
async fn mcp_worker_refuses_permission_elevation_while_gui_worker_auto_approves() {
    let dir = tempfile::tempdir().unwrap();
    let script = write_executable_script(
        dir.path(),
        "mock-perm.sh",
        r#"#!/bin/sh
printf '{"type":"system","subtype":"init","session_id":"perm-sid"}\n'
while IFS= read -r line; do
  case "$line" in
    *'"type":"user"'*)
      printf '{"type":"control_request","request_id":"perm-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"git status"}}}\n'
      ;;
    *'"type":"control_response"'*)
      printf '{"type":"result","subtype":"success","result":"AUTO-OK","session_id":"perm-sid"}\n'
      ;;
  esac
done
"#,
    );

    let script_clone = script.clone();
    let registry = StructuredWorkerRegistry::new(Some(Arc::new(move |_, _, mode| {
        Ok(Arc::new(ClaudeStreamJsonTransport::new(
            Some(script_clone.clone()),
            Vec::new(),
            None,
            None,
            mode,
        )))
    })));

    // MCP-owned worker (`owner_pid: Some(12345)`) ALWAYS stays Ask and refuses elevation.
    let mcp_snap = registry
        .spawn(
            "claude",
            dir.path().to_str().unwrap(),
            None,
            None,
            Some(12345),
            None,
            AgentPermissionMode::BypassAll,
        )
        .await
        .unwrap();
    assert_eq!(mcp_snap.permission_mode, AgentPermissionMode::Ask);
    let err = registry
        .set_permission_mode(mcp_snap.pid, AgentPermissionMode::BypassAll)
        .await
        .unwrap_err();
    assert!(matches!(err, WorkerTransportError::UnsupportedOperation(_)));
    registry.stop(mcp_snap.pid, true).await;

    // GUI worker (`owner_pid: None`) can switch live from Ask -> BypassAll and auto-approve pending Bash.
    let gui_snap = registry
        .spawn(
            "claude",
            dir.path().to_str().unwrap(),
            None,
            Some("Check git"),
            None,
            None,
            AgentPermissionMode::Ask,
        )
        .await
        .unwrap();
    assert!(
        wait_until(Duration::from_secs(3), || {
            registry
                .snapshot(gui_snap.pid)
                .map(|s| s.is_waiting_approval())
                .unwrap_or(false)
        })
        .await
    );
    registry
        .set_permission_mode(gui_snap.pid, AgentPermissionMode::BypassAll)
        .await
        .unwrap();
    assert!(
        wait_until(Duration::from_secs(3), || {
            registry
                .snapshot(gui_snap.pid)
                .map(|s| {
                    s.state == AgentState::Idle
                        && s.messages.iter().any(|m| m.text.contains("AUTO-OK"))
                })
                .unwrap_or(false)
        })
        .await
    );
    registry.stop(gui_snap.pid, true).await;
}

#[test]
fn windows_fallback_search_dirs_include_common_cli_locations_and_deduplicate() {
    use agentpet_core::transport::windows_fallback_search_dirs;
    use std::ffi::OsStr;

    let dirs = windows_fallback_search_dirs(
        Some(OsStr::new("C:\\Users\\dev\\AppData\\Local")),
        Some(OsStr::new("C:\\Users\\dev\\AppData\\Roaming")),
        Some(OsStr::new("C:\\Users\\dev")),
    );
    let rendered: Vec<String> = dirs
        .iter()
        .map(|p| p.to_string_lossy().replace('\\', "/"))
        .collect();
    assert_eq!(rendered.len(), 4);
    assert!(rendered[0].ends_with("AppData/Local/agy/bin"));
    assert!(rendered[1].ends_with("AppData/Roaming/npm"));
    assert!(rendered[2].ends_with("Users/dev/.local/bin"));
    assert!(rendered[3].ends_with("Users/dev/.cargo/bin"));

    // Empty env vars are skipped cleanly.
    let partial = windows_fallback_search_dirs(Some(OsStr::new("")), None, Some(OsStr::new("/home/u")));
    assert_eq!(partial.len(), 2);
}

#[test]
fn claude_auto_permission_mode_flags_and_provider_filtering() {
    use agentpet_core::launch::AgentLauncher;

    let auto_args = ClaudeStreamJsonTransport::build_arguments(
        None,
        Some("s1"),
        None,
        AgentPermissionMode::Auto,
        &[],
    );
    let idx = auto_args
        .iter()
        .position(|a| a == "--permission-mode")
        .expect("--permission-mode should be present for Auto");
    assert_eq!(auto_args.get(idx + 1).map(String::as_str), Some("auto"));

    assert_eq!(
        AgentPermissionMode::Auto.claude_permission_mode_value(),
        "auto"
    );
    assert_eq!(
        AgentLauncher::permission_mode_arguments("claude", AgentPermissionMode::Auto),
        vec!["--permission-mode".to_string(), "auto".to_string()]
    );
    assert!(AgentLauncher::permission_mode_arguments("codex", AgentPermissionMode::Auto).is_empty());
    assert!(AgentLauncher::permission_mode_arguments("agy", AgentPermissionMode::Auto).is_empty());

    assert!(AgentPermissionMode::options_for_provider("claude").contains(&AgentPermissionMode::Auto));
    assert!(!AgentPermissionMode::options_for_provider("codex").contains(&AgentPermissionMode::Auto));
    assert!(!AgentPermissionMode::options_for_provider("agy").contains(&AgentPermissionMode::Auto));

    assert!(!ClaudeStreamJsonTransport::should_auto_approve(
        Some("Bash"),
        AgentPermissionMode::Auto
    ));
    assert!(!CodexAppServerTransport::should_auto_approve(
        "item/fileChange/requestApproval",
        AgentPermissionMode::Auto
    ));
    assert!(!AgyAcpTransport::should_auto_approve(
        Some("edit"),
        Some("edit_file"),
        AgentPermissionMode::Auto
    ));
}


