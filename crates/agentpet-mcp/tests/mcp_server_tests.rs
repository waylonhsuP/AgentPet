use agentpet_core::control::{
    AgentControlConfig, AgentControlDependencies, AgentControlService, LocalControlServer,
    LocalControlServerConfig,
};
use agentpet_core::hooks::HookSessionRegistry;
use agentpet_core::models::{WorkerEvent, WorkerTransportError};
use agentpet_core::transport::{AgentWorkerTransport, StructuredWorkerRegistry};
use agentpet_mcp::{ControlClientConfig, McpServer};
use async_trait::async_trait;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;

struct MockMcpWorker {
    provider: String,
    pid: i32,
    started: AtomicBool,
    tx: mpsc::UnboundedSender<WorkerEvent>,
    rx: Mutex<Option<mpsc::UnboundedReceiver<WorkerEvent>>>,
}

impl MockMcpWorker {
    fn new(provider: &str, pid: i32) -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        Self {
            provider: provider.to_string(),
            pid,
            started: AtomicBool::new(false),
            tx,
            rx: Mutex::new(Some(rx)),
        }
    }
}

#[async_trait]
impl AgentWorkerTransport for MockMcpWorker {
    fn provider_id(&self) -> &str {
        &self.provider
    }
    fn pid(&self) -> Option<i32> {
        self.started.load(Ordering::SeqCst).then_some(self.pid)
    }
    fn session_id(&self) -> Option<String> {
        Some(format!("mcp-sid-{}", self.pid))
    }
    fn take_event_receiver(&self) -> Option<mpsc::UnboundedReceiver<WorkerEvent>> {
        self.rx.lock().unwrap().take()
    }
    async fn start(
        &self,
        _cwd: &str,
        _model: Option<&str>,
        initial_prompt: Option<&str>,
    ) -> Result<(), WorkerTransportError> {
        self.started.store(true, Ordering::SeqCst);
        if initial_prompt.is_some() {
            let _ = self.tx.send(WorkerEvent::TurnCompleted {
                result: "MCP-WORKER-READY".into(),
            });
        }
        Ok(())
    }
    async fn send(&self, prompt: &str) -> Result<(), WorkerTransportError> {
        let _ = self.tx.send(WorkerEvent::TurnCompleted {
            result: format!("ECHO:{prompt}"),
        });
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
        let _ = self.tx.send(WorkerEvent::Exited { exit_code: 0 });
        Ok(())
    }
}

#[tokio::test]
async fn mcp_server_end_to_end_jsonrpc_and_all_six_tools() {
    let dir = tempfile::tempdir().unwrap();
    let token_path = dir.path().join("control.token");
    let next_pid = Arc::new(AtomicI32::new(81000));
    let np = Arc::clone(&next_pid);

    let registry = Arc::new(StructuredWorkerRegistry::new(Some(Arc::new(
        move |provider, _, _| {
            let pid = np.fetch_add(1, Ordering::SeqCst);
            Ok(Arc::new(MockMcpWorker::new(provider, pid)) as Arc<dyn AgentWorkerTransport>)
        },
    ))));
    let control = Arc::new(AgentControlService::new(
        AgentControlDependencies::with_registry(Arc::clone(&registry)),
        AgentControlConfig::default(),
    ));
    let server = LocalControlServer::start(
        LocalControlServerConfig {
            http_port: 0,
            control_token_path: Some(token_path.clone()),
            control_token: None,
        },
        control,
        Arc::new(HookSessionRegistry::new()),
        None,
    )
    .await
    .unwrap();

    let mcp = McpServer::new(ControlClientConfig {
        port: server.bound_port(),
        token_path: token_path.clone(),
        caller_pid: 44444,
    });

    // 1. initialize + notifications/initialized + ping + tools/list
    let init = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2025-03-26"}
        }).to_string())
        .await
        .unwrap();
    assert_eq!(init["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(init["result"]["serverInfo"]["name"], "AgentPetMCP");

    // Notification must produce NO response.
    let notif = mcp
        .handle_line(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"}).to_string())
        .await;
    assert!(notif.is_none());

    let ping = mcp
        .handle_line(&json!({"jsonrpc": "2.0", "id": 2, "method": "ping"}).to_string())
        .await
        .unwrap();
    assert_eq!(ping["result"], json!({}));

    let tools_list = mcp
        .handle_line(&json!({"jsonrpc": "2.0", "id": 3, "method": "tools/list"}).to_string())
        .await
        .unwrap();
    let tool_names: Vec<&str> = tools_list["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    assert_eq!(
        tool_names,
        vec![
            "list_agents",
            "spawn_agent",
            "send_to_agent",
            "read_agent_output",
            "wait_for_agents",
            "stop_agent"
        ]
    );

    // 2. spawn_agent
    let spawn_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "spawn_agent",
                "arguments": {
                    "providerId": "claude",
                    "directoryPath": dir.path().to_string_lossy(),
                    "initialPrompt": "hello"
                }
            }
        }).to_string())
        .await
        .unwrap();
    assert_eq!(spawn_res["result"]["isError"], false);
    let spawn_body: Value =
        serde_json::from_str(spawn_res["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let worker_pid = spawn_body["pid"].as_i64().unwrap();
    assert_eq!(spawn_body["ownerPid"], 44444);

    // 3. list_agents
    let list_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {"name": "list_agents", "arguments": {}}
        }).to_string())
        .await
        .unwrap();
    assert_eq!(list_res["result"]["isError"], false);
    let list_body: Value =
        serde_json::from_str(list_res["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(list_body["count"], 1);

    // 4. send_to_agent
    let send_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 6,
            "method": "tools/call",
            "params": {
                "name": "send_to_agent",
                "arguments": {"pid": worker_pid, "text": "ping-worker"}
            }
        }).to_string())
        .await
        .unwrap();
    assert_eq!(send_res["result"]["isError"], false);

    // 5. wait_for_agents
    let wait_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 7,
            "method": "tools/call",
            "params": {
                "name": "wait_for_agents",
                "arguments": {"pids": [worker_pid], "timeoutSeconds": 5, "mode": "all"}
            }
        }).to_string())
        .await
        .unwrap();
    assert_eq!(wait_res["result"]["isError"], false);
    let wait_body: Value =
        serde_json::from_str(wait_res["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(wait_body["results"][0]["reason"], "completed");

    // 6. read_agent_output
    let out_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 8,
            "method": "tools/call",
            "params": {
                "name": "read_agent_output",
                "arguments": {"pid": worker_pid, "limit": 10}
            }
        }).to_string())
        .await
        .unwrap();
    assert_eq!(out_res["result"]["isError"], false);
    let out_body: Value =
        serde_json::from_str(out_res["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert!(out_body["messages"]
        .as_array()
        .unwrap()
        .iter()
        .any(|m| m["text"] == "ECHO:ping-worker"));

    // 7. stop_agent
    let stop_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 9,
            "method": "tools/call",
            "params": {
                "name": "stop_agent",
                "arguments": {"pid": worker_pid}
            }
        }).to_string())
        .await
        .unwrap();
    assert_eq!(stop_res["result"]["isError"], false);

    // 8. After server stops (token cleaned up), MCP returns a clear tool error.
    server.stop().await;
    let offline_res = mcp
        .handle_line(&json!({
            "jsonrpc": "2.0",
            "id": 10,
            "method": "tools/call",
            "params": {"name": "list_agents", "arguments": {}}
        }).to_string())
        .await
        .unwrap();
    assert_eq!(offline_res["result"]["isError"], true);
    assert!(offline_res["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("control token not found"));
}
