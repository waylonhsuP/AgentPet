use agentpet_core::control::{
    AgentControlConfig, AgentControlDependencies, AgentControlService, ControlTokenStore,
    LocalControlServer, LocalControlServerConfig,
};
use agentpet_core::hooks::HookSessionRegistry;
use agentpet_core::models::{
    AgentInstance, AgentPermissionMode, AgentState, AgentTheme, ApprovalRequest, ChatMessage,
    ChatRole, ChatSessionHistory, WorkerEvent, WorkerTransportError,
};
use agentpet_core::transport::{AgentWorkerTransport, StructuredWorkerRegistry};
use async_trait::async_trait;
use chrono::Utc;
use reqwest::Client;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

struct MockControlTransport {
    provider: String,
    assigned_pid: i32,
    session_id: String,
    started: AtomicBool,
    tx: mpsc::UnboundedSender<WorkerEvent>,
    rx: Mutex<Option<mpsc::UnboundedReceiver<WorkerEvent>>>,
    sent_prompts: Arc<Mutex<Vec<String>>>,
    terminated_log: Arc<Mutex<Vec<i32>>>,
}

impl MockControlTransport {
    fn new(
        provider: &str,
        pid: i32,
        session_id: &str,
        terminated_log: Arc<Mutex<Vec<i32>>>,
    ) -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        Self {
            provider: provider.to_string(),
            assigned_pid: pid,
            session_id: session_id.to_string(),
            started: AtomicBool::new(false),
            tx,
            rx: Mutex::new(Some(rx)),
            sent_prompts: Arc::new(Mutex::new(Vec::new())),
            terminated_log,
        }
    }

    fn emit(&self, ev: WorkerEvent) {
        let _ = self.tx.send(ev);
    }
}

#[async_trait]
impl AgentWorkerTransport for MockControlTransport {
    fn provider_id(&self) -> &str {
        &self.provider
    }
    fn pid(&self) -> Option<i32> {
        self.started
            .load(Ordering::SeqCst)
            .then_some(self.assigned_pid)
    }
    fn session_id(&self) -> Option<String> {
        Some(self.session_id.clone())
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
        let _ = self.tx.send(WorkerEvent::SessionReady {
            session_id: self.session_id.clone(),
            transcript_path: None,
        });
        Ok(())
    }
    async fn send(&self, prompt: &str) -> Result<(), WorkerTransportError> {
        self.sent_prompts.lock().unwrap().push(prompt.to_string());
        Ok(())
    }
    async fn respond_approval(
        &self,
        _request_id: &str,
        _allow: bool,
    ) -> Result<(), WorkerTransportError> {
        Ok(())
    }
    async fn stop(&self, _force: bool) -> Result<(), WorkerTransportError> {
        self.terminated_log.lock().unwrap().push(self.assigned_pid);
        let _ = self.tx.send(WorkerEvent::Exited { exit_code: 0 });
        Ok(())
    }
}

fn http_client() -> Client {
    Client::builder().no_proxy().build().unwrap()
}

#[tokio::test]
async fn control_server_auth_token_permissions_health_and_hooks() {
    let dir = tempfile::tempdir().unwrap();
    let token_path = dir.path().join("control.token");
    let term_log = Arc::new(Mutex::new(Vec::new()));
    let transport = Arc::new(MockControlTransport::new(
        "claude",
        42424,
        "sess-auth-1",
        Arc::clone(&term_log),
    ));
    let tf = Arc::clone(&transport);
    let registry = Arc::new(StructuredWorkerRegistry::new(Some(Arc::new(
        move |_, _, _| Ok(Arc::clone(&tf) as Arc<dyn AgentWorkerTransport>),
    ))));

    registry
        .spawn(
            "claude",
            dir.path().to_str().unwrap(),
            None,
            Some("Editing server.rs"),
            None,
            None,
            AgentPermissionMode::Ask,
        )
        .await
        .unwrap();

    let control = Arc::new(AgentControlService::new(
        AgentControlDependencies::with_registry(Arc::clone(&registry)),
        AgentControlConfig::default(),
    ));
    let hook_registry = Arc::new(HookSessionRegistry::new());
    let server = LocalControlServer::start(
        LocalControlServerConfig {
            http_port: 0,
            control_token_path: Some(token_path.clone()),
            control_token: None,
        },
        control,
        Arc::clone(&hook_registry),
        None,
    )
    .await
    .unwrap();

    let port = server.bound_port();
    assert!(port > 0);

    // Token file has 64 hex chars and 0600 permissions on Unix.
    let token = ControlTokenStore::read_token(&token_path).unwrap();
    assert_eq!(token.len(), 64);
    assert_eq!(token, server.active_token());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&token_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    let client = http_client();
    let base = format!("http://127.0.0.1:{port}");

    // 1. GET /health and POST /hooks/claude remain unauthenticated.
    let health = client.get(format!("{base}/health")).send().await.unwrap();
    assert_eq!(health.status(), 200);

    let hook_res = client
        .post(format!("{base}/hooks/claude"))
        .json(&json!({
            "hook_event_name": "SessionStart",
            "session_id": "hook-s1",
            "cwd": dir.path().to_string_lossy(),
            "pid": 19001
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(hook_res.status(), 200);
    assert_eq!(hook_registry.all_bindings().len(), 1);

    // 2. GET /agents without auth or wrong Bearer token -> 401.
    let no_auth = client.get(format!("{base}/agents")).send().await.unwrap();
    assert_eq!(no_auth.status(), 401);

    let bad_auth = client
        .get(format!("{base}/agents"))
        .header("Authorization", "Bearer wrong-token")
        .send()
        .await
        .unwrap();
    assert_eq!(bad_auth.status(), 401);

    // 3. GET /agents with valid Bearer token -> 200 with full schema including isManagedPTY.
    let ok_resp = client
        .get(format!("{base}/agents"))
        .header("Authorization", format!("Bearer {token}"))
        .send()
        .await
        .unwrap();
    assert_eq!(ok_resp.status(), 200);
    let json: Value = ok_resp.json().await.unwrap();
    assert_eq!(json["ok"], true);
    let agents = json["agents"].as_array().unwrap();
    assert_eq!(agents.len(), 1);
    assert_eq!(agents[0]["pid"], 42424);
    assert_eq!(agents[0]["isManagedPTY"], true);
    assert_eq!(agents[0]["transportMode"], "structured");
    assert_eq!(agents[0]["state"], "working");

    // 4. Stopping server cleans up token file.
    server.stop().await;
    assert!(!token_path.exists());
}

#[tokio::test]
async fn per_manager_quota_manual_unlimited_and_cross_manager_403_protection() {
    let dir = tempfile::tempdir().unwrap();
    let next_pid = Arc::new(AtomicI32::new(71000));
    let terminated_log = Arc::new(Mutex::new(Vec::new()));

    let np = Arc::clone(&next_pid);
    let tl = Arc::clone(&terminated_log);
    let registry = Arc::new(StructuredWorkerRegistry::new(Some(Arc::new(
        move |provider, _, _| {
            let pid = np.fetch_add(1, Ordering::SeqCst);
            Ok(Arc::new(MockControlTransport::new(
                provider,
                pid,
                &format!("sid-{pid}"),
                Arc::clone(&tl),
            )) as Arc<dyn AgentWorkerTransport>)
        },
    ))));

    // Seed 10 GUI manual agents (`owner_pid: None`) — must NEVER count toward any manager's 6-worker quota.
    let mut manual_pids = Vec::new();
    for _ in 0..10 {
        let snap = registry
            .spawn(
                "claude",
                dir.path().to_str().unwrap(),
                None,
                None,
                None,
                None,
                AgentPermissionMode::Ask,
            )
            .await
            .unwrap();
        manual_pids.push(snap.pid);
    }
    let manual_pid = manual_pids[0];

    let manager_a_pid = 10001;
    let manager_a_mcp_pid = 10100;
    let manager_b_pid = 20002;
    let manager_b_mcp_pid = 20200;

    let mut deps = AgentControlDependencies::with_registry(Arc::clone(&registry));
    let dir_str = dir.path().to_string_lossy().to_string();
    deps.list_monitor_agents = Arc::new(move || {
        vec![
            AgentInstance {
                pid: manager_a_pid,
                provider_id: "claude".into(),
                cli_display_name: "Claude Code".into(),
                theme: AgentTheme::Claude,
                cwd: Some(dir_str.clone()),
                project_label: "mgr-a".into(),
                state: AgentState::Working,
                status_detail: "Coordinating".into(),
                status_source: "claude-log".into(),
                last_activity: Some(Utc::now()),
                started_at: Some(Utc::now()),
                launch_args: "claude".into(),
            },
            AgentInstance {
                pid: manager_b_pid,
                provider_id: "codex".into(),
                cli_display_name: "Codex CLI".into(),
                theme: AgentTheme::Codex,
                cwd: Some(dir_str.clone()),
                project_label: "mgr-b".into(),
                state: AgentState::Working,
                status_detail: "Coordinating".into(),
                status_source: "codex-log".into(),
                last_activity: Some(Utc::now()),
                started_at: Some(Utc::now()),
                launch_args: "codex".into(),
            },
        ]
    });
    deps.resolve_ancestors = Arc::new(move |caller| {
        if caller == manager_a_mcp_pid {
            vec![10050, manager_a_pid]
        } else if caller == manager_b_mcp_pid {
            vec![manager_b_pid]
        } else {
            Vec::new()
        }
    });

    let control = Arc::new(AgentControlService::new(deps, AgentControlConfig::default()));
    assert_eq!(control.resolve_manager_pid(manager_a_mcp_pid), manager_a_pid);
    assert_eq!(control.resolve_manager_pid(manager_b_mcp_pid), manager_b_pid);
    assert_eq!(control.resolve_manager_pid(33333), 33333);

    let server = LocalControlServer::start(
        LocalControlServerConfig {
            http_port: 0,
            control_token_path: None,
            control_token: Some("quota-token".into()),
        },
        control,
        Arc::new(HookSessionRegistry::new()),
        None,
    )
    .await
    .unwrap();

    let client = http_client();
    let base = format!("http://127.0.0.1:{}", server.bound_port());
    let spawn_body = json!({
        "providerId": "codex",
        "directoryPath": dir.path().to_string_lossy()
    });

    // Manager A spawns 6 workers; 7th gets 429.
    let mut mgr_a_workers = Vec::new();
    for _ in 0..6 {
        let resp = client
            .post(format!("{base}/agents/spawn"))
            .header("Authorization", "Bearer quota-token")
            .header("X-AgentPet-Caller-PID", manager_a_mcp_pid.to_string())
            .json(&spawn_body)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let j: Value = resp.json().await.unwrap();
        assert_eq!(j["ownerPid"], manager_a_pid);
        mgr_a_workers.push(j["pid"].as_i64().unwrap() as i32);
    }
    let a7 = client
        .post(format!("{base}/agents/spawn"))
        .header("Authorization", "Bearer quota-token")
        .header("X-AgentPet-Caller-PID", manager_a_mcp_pid.to_string())
        .json(&spawn_body)
        .send()
        .await
        .unwrap();
    assert_eq!(a7.status(), 429);

    // Manager B independently spawns 6 workers; 7th gets 429.
    let mut mgr_b_workers = Vec::new();
    for _ in 0..6 {
        let resp = client
            .post(format!("{base}/agents/spawn"))
            .header("Authorization", "Bearer quota-token")
            .header("X-AgentPet-Caller-PID", manager_b_mcp_pid.to_string())
            .json(&spawn_body)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200);
        let j: Value = resp.json().await.unwrap();
        assert_eq!(j["ownerPid"], manager_b_pid);
        mgr_b_workers.push(j["pid"].as_i64().unwrap() as i32);
    }
    let b7 = client
        .post(format!("{base}/agents/spawn"))
        .header("Authorization", "Bearer quota-token")
        .header("X-AgentPet-Caller-PID", manager_b_mcp_pid.to_string())
        .json(&spawn_body)
        .send()
        .await
        .unwrap();
    assert_eq!(b7.status(), 429);

    // Cross-manager DELETE, manual session DELETE, and unmanaged external PID DELETE all return 403.
    for target in [mgr_b_workers[0], manual_pid, 99999] {
        let res = client
            .delete(format!("{base}/agents/{target}"))
            .header("Authorization", "Bearer quota-token")
            .header("X-AgentPet-Caller-PID", manager_a_mcp_pid.to_string())
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), 403, "Expected 403 for target {target}");
    }
    assert!(terminated_log.lock().unwrap().is_empty());

    // Manager A deletes its own worker -> 200, freeing a slot for a replacement worker.
    let own_del = client
        .delete(format!("{base}/agents/{}", mgr_a_workers[0]))
        .header("Authorization", "Bearer quota-token")
        .header("X-AgentPet-Caller-PID", manager_a_mcp_pid.to_string())
        .send()
        .await
        .unwrap();
    assert_eq!(own_del.status(), 200);
    assert_eq!(*terminated_log.lock().unwrap(), vec![mgr_a_workers[0]]);

    let replacement = client
        .post(format!("{base}/agents/spawn"))
        .header("Authorization", "Bearer quota-token")
        .header("X-AgentPet-Caller-PID", manager_a_mcp_pid.to_string())
        .json(&spawn_body)
        .send()
        .await
        .unwrap();
    assert_eq!(replacement.status(), 200);

    server.stop().await;
}

#[tokio::test]
async fn control_server_send_guards_wait_early_return_and_large_output() {
    let dir = tempfile::tempdir().unwrap();
    let term_log = Arc::new(Mutex::new(Vec::new()));
    let worker_pid = 51001;
    let transport = Arc::new(MockControlTransport::new(
        "claude",
        worker_pid,
        "sess-wait-1",
        Arc::clone(&term_log),
    ));
    let tf = Arc::clone(&transport);
    let registry = Arc::new(StructuredWorkerRegistry::new(Some(Arc::new(
        move |_, _, _| Ok(Arc::clone(&tf) as Arc<dyn AgentWorkerTransport>),
    ))));

    registry
        .spawn(
            "claude",
            dir.path().to_str().unwrap(),
            None,
            Some("Run suite"),
            Some(10001),
            None,
            AgentPermissionMode::Ask,
        )
        .await
        .unwrap();

    let huge_text = "A".repeat(160_000);
    let huge_clone = huge_text.clone();
    let dir_str = dir.path().to_string_lossy().to_string();
    let mut deps = AgentControlDependencies::with_registry(Arc::clone(&registry));
    deps.list_monitor_agents = Arc::new(move || {
        vec![AgentInstance {
            pid: 62001,
            provider_id: "claude".into(),
            cli_display_name: "Claude Code".into(),
            theme: AgentTheme::Claude,
            cwd: Some(dir_str.clone()),
            project_label: "huge".into(),
            state: AgentState::Idle,
            status_detail: "Idle".into(),
            status_source: "claude-log".into(),
            last_activity: Some(Utc::now()),
            started_at: Some(Utc::now()),
            launch_args: "claude".into(),
        }]
    });
    deps.load_history = Arc::new(move |_, limit| ChatSessionHistory {
        session_id: Some("sess-big".into()),
        transcript_path: None,
        messages: (0..limit.max(5))
            .map(|i| {
                let text = if i == limit.max(5) - 1 {
                    huge_clone.clone()
                } else {
                    format!("msg-{i}")
                };
                ChatMessage::new(ChatRole::Assistant, text, None, None)
            })
            .collect(),
        current_model: Some("sonnet".into()),
    });

    let cfg = AgentControlConfig {
        wait_poll_interval: Duration::from_millis(60),
        ..Default::default()
    };
    let control = Arc::new(AgentControlService::new(deps, cfg));
    let server = LocalControlServer::start(
        LocalControlServerConfig {
            http_port: 0,
            control_token_path: None,
            control_token: Some("ctrl-token".into()),
        },
        control,
        Arc::new(HookSessionRegistry::new()),
        None,
    )
    .await
    .unwrap();

    let client = http_client();
    let base = format!("http://127.0.0.1:{}", server.bound_port());

    // 1. SlashCommandGuard rejects /usage & /resume (400), allows /skill (200); self-send returns 403.
    for blocked in ["/usage", "/resume"] {
        let r = client
            .post(format!("{base}/agents/{worker_pid}/send"))
            .header("Authorization", "Bearer ctrl-token")
            .json(&json!({"text": blocked}))
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 400);
    }
    let skill_ok = client
        .post(format!("{base}/agents/{worker_pid}/send"))
        .header("Authorization", "Bearer ctrl-token")
        .json(&json!({"text": "/skill"}))
        .send()
        .await
        .unwrap();
    assert_eq!(skill_ok.status(), 200);

    let self_send = client
        .post(format!("{base}/agents/{worker_pid}/send"))
        .header("Authorization", "Bearer ctrl-token")
        .header("X-AgentPet-Caller-PID", worker_pid.to_string())
        .json(&json!({"text": "hi"}))
        .send()
        .await
        .unwrap();
    assert_eq!(self_send.status(), 403);

    // 2. waiting_approval returns 409 on send AND reports consistent waiting_approval across /agents, /output, /wait.
    transport.emit(WorkerEvent::ApprovalRequired(ApprovalRequest::new(
        "req-409",
        "Bash",
        Some("Bash".into()),
        "rm -rf /tmp/demo",
    )));
    tokio::time::sleep(Duration::from_millis(50)).await;

    let conflict = client
        .post(format!("{base}/agents/{worker_pid}/send"))
        .header("Authorization", "Bearer ctrl-token")
        .json(&json!({"text": "1"}))
        .send()
        .await
        .unwrap();
    assert_eq!(conflict.status(), 409);

    let out_j: Value = client
        .get(format!("{base}/agents/{worker_pid}/output"))
        .header("Authorization", "Bearer ctrl-token")
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(out_j["state"], "waiting_approval");

    let wait_j: Value = client
        .post(format!("{base}/agents/wait"))
        .header("Authorization", "Bearer ctrl-token")
        .json(&json!({"pids": [worker_pid], "timeoutSeconds": 10}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(wait_j["results"][0]["reason"], "waiting_approval");
    assert_eq!(wait_j["results"][0]["state"], "waiting_approval");

    // 3. Approve -> turn completes asynchronously -> /agents/wait returns early well under timeout!
    registry
        .respond_approval(worker_pid, "req-409", true)
        .await
        .unwrap();
    let t_bg = Arc::clone(&transport);
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(150)).await;
        t_bg.emit(WorkerEvent::TurnCompleted {
            result: "ALL-TESTS-PASSED".into(),
        });
    });

    let t0 = Instant::now();
    let done_j: Value = client
        .post(format!("{base}/agents/{worker_pid}/wait"))
        .header("Authorization", "Bearer ctrl-token")
        .json(&json!({"timeoutSeconds": 15}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(t0.elapsed() < Duration::from_secs(3));
    assert_eq!(done_j["timedOut"], false);
    assert_eq!(done_j["results"][0]["reason"], "completed");
    assert_eq!(
        done_j["results"][0]["lastAssistantMessage"],
        "ALL-TESTS-PASSED"
    );

    // 4. Large >150KB response streams intact over real TCP loopback.
    let big_resp = client
        .get(format!("{base}/agents/62001/output?limit=2"))
        .header("Authorization", "Bearer ctrl-token")
        .send()
        .await
        .unwrap();
    assert_eq!(big_resp.status(), 200);
    let big_bytes = big_resp.bytes().await.unwrap();
    assert!(big_bytes.len() > 150_000);
    let big_json: Value = serde_json::from_slice(&big_bytes).unwrap();
    assert_eq!(big_json["messages"].as_array().unwrap().len(), 2);

    server.stop().await;
}
