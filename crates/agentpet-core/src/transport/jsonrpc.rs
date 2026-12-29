use crate::models::WorkerTransportError;
use crate::transport::ndjson_subprocess::NdjsonSubprocess;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::oneshot;

/// JSON-RPC 2.0 request ID (integer or string) with canonical HashMap key.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum JsonRpcId {
    Int(i64),
    Str(String),
}

impl JsonRpcId {
    pub fn from_value(v: &Value) -> Option<Self> {
        if let Some(i) = v.as_i64() {
            Some(Self::Int(i))
        } else if let Some(u) = v.as_u64() {
            Some(Self::Int(u as i64))
        } else {
            v.as_str().map(|s| Self::Str(s.to_string()))
        }
    }

    pub fn to_value(&self) -> Value {
        match self {
            JsonRpcId::Int(i) => json!(i),
            JsonRpcId::Str(s) => json!(s),
        }
    }

    pub fn id_key(&self) -> String {
        match self {
            JsonRpcId::Int(i) => format!("n:{i}"),
            JsonRpcId::Str(s) => format!("s:{s}"),
        }
    }
}

pub type NotificationCallback = Arc<dyn Fn(String, Value) + Send + Sync>;
pub type ServerRequestCallback = Arc<dyn Fn(JsonRpcId, String, Value) + Send + Sync>;
pub type ClientExitCallback = Arc<dyn Fn(i32) + Send + Sync>;

struct ClientState {
    stopped: bool,
    next_id: i64,
    pending: HashMap<String, oneshot::Sender<Result<Value, WorkerTransportError>>>,
}

/// RAII drop guard ensuring that if `send_request` is cancelled (e.g. task abort or timeout),
/// its entry is immediately removed from `pending` without leaking memory.
struct PendingRequestGuard {
    state: Arc<Mutex<ClientState>>,
    key: String,
    armed: bool,
}

impl PendingRequestGuard {
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PendingRequestGuard {
    fn drop(&mut self) {
        if self.armed {
            let mut s = self.state.lock().unwrap();
            s.pending.remove(&self.key);
        }
    }
}

/// Zero-dependency JSON-RPC 2.0 over stdio (NDJSON) client shared by `CodexAppServerTransport`
/// (`codex app-server`) and `AgyAcpTransport` (`agy acp`), composed on top of `NdjsonSubprocess`.
pub struct StdioJsonRpcClient {
    subprocess: NdjsonSubprocess,
    state: Arc<Mutex<ClientState>>,
}

impl Default for StdioJsonRpcClient {
    fn default() -> Self {
        Self::new()
    }
}

impl StdioJsonRpcClient {
    pub fn new() -> Self {
        Self {
            subprocess: NdjsonSubprocess::new(),
            state: Arc::new(Mutex::new(ClientState {
                stopped: false,
                next_id: 1,
                pending: HashMap::new(),
            })),
        }
    }

    pub fn pid(&self) -> Option<i32> {
        self.subprocess.pid()
    }

    pub fn is_running(&self) -> bool {
        let stopped = self.state.lock().unwrap().stopped;
        !stopped && self.subprocess.is_running()
    }

    pub fn recent_stderr(&self) -> String {
        self.subprocess.recent_stderr()
    }

    pub fn pending_request_count(&self) -> usize {
        self.state.lock().unwrap().pending.len()
    }

    pub async fn start(
        &self,
        executable: &Path,
        arguments: &[String],
        cwd: &str,
        on_notification: Option<NotificationCallback>,
        on_server_request: Option<ServerRequestCallback>,
        on_exit: Option<ClientExitCallback>,
    ) -> Result<(), WorkerTransportError> {
        {
            let mut s = self.state.lock().unwrap();
            s.stopped = false;
        }

        let state_for_line = Arc::clone(&self.state);
        let on_line = Arc::new(move |line: String| {
            handle_incoming_line(
                &line,
                &state_for_line,
                on_notification.as_ref(),
                on_server_request.as_ref(),
            );
        });

        let state_for_exit = Arc::clone(&self.state);
        let on_exit_cb = Arc::new(move |code: i32| {
            let drained: Vec<oneshot::Sender<Result<Value, WorkerTransportError>>> = {
                let mut s = state_for_exit.lock().unwrap();
                s.stopped = true;
                s.pending.drain().map(|(_, tx)| tx).collect()
            };
            for tx in drained {
                let _ = tx.send(Err(WorkerTransportError::AlreadyStopped));
            }
            if let Some(cb) = on_exit.as_ref() {
                cb(code);
            }
        });

        let label = executable
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("jsonrpc");
        self.subprocess
            .start(executable, arguments, cwd, label, on_line, on_exit_cb)
            .await
    }

    /// Sends a JSON-RPC 2.0 request and awaits its response.
    /// `timeout == Duration::ZERO` disables the timeout (used for unbounded ACP `session/prompt`).
    /// Dropping/cancelling the returned future immediately removes the pending entry.
    pub async fn send_request(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, WorkerTransportError> {
        let (req_id, key, rx) = {
            let mut s = self.state.lock().unwrap();
            if s.stopped || !self.subprocess.is_running() {
                return Err(WorkerTransportError::AlreadyStopped);
            }
            let id = s.next_id;
            s.next_id += 1;
            let key = JsonRpcId::Int(id).id_key();
            let (tx, rx) = oneshot::channel();
            s.pending.insert(key.clone(), tx);
            (id, key, rx)
        };

        let mut guard = PendingRequestGuard {
            state: Arc::clone(&self.state),
            key: key.clone(),
            armed: true,
        };

        let envelope = json!({
            "jsonrpc": "2.0",
            "id": req_id,
            "method": method,
            "params": params,
        });

        if let Err(err) = self
            .subprocess
            .write_json_line(&envelope, "JSON-RPC stdin")
            .await
        {
            return Err(err);
        }

        let response = if timeout.is_zero() {
            rx.await
                .unwrap_or(Err(WorkerTransportError::AlreadyStopped))
        } else {
            match tokio::time::timeout(timeout, rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(WorkerTransportError::AlreadyStopped),
                Err(_) => Err(WorkerTransportError::Timeout(format!(
                    "{method} 逾時（{}s）",
                    timeout.as_secs()
                ))),
            }
        };

        if response.is_ok() {
            guard.disarm();
        }
        response
    }

    pub async fn send_notification(
        &self,
        method: &str,
        params: Value,
    ) -> Result<(), WorkerTransportError> {
        let envelope = json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        });
        self.subprocess
            .write_json_line(&envelope, "JSON-RPC stdin")
            .await
    }

    pub async fn send_result_response(
        &self,
        id: &JsonRpcId,
        result: Value,
    ) -> Result<(), WorkerTransportError> {
        let envelope = json!({
            "jsonrpc": "2.0",
            "id": id.to_value(),
            "result": result,
        });
        self.subprocess
            .write_json_line(&envelope, "JSON-RPC stdin")
            .await
    }

    pub async fn send_error_response(
        &self,
        id: &JsonRpcId,
        code: i32,
        message: &str,
    ) -> Result<(), WorkerTransportError> {
        let envelope = json!({
            "jsonrpc": "2.0",
            "id": id.to_value(),
            "error": {
                "code": code,
                "message": message,
            },
        });
        self.subprocess
            .write_json_line(&envelope, "JSON-RPC stdin")
            .await
    }

    pub async fn stop(&self, force: bool) {
        let drained: Vec<oneshot::Sender<Result<Value, WorkerTransportError>>> = {
            let mut s = self.state.lock().unwrap();
            s.stopped = true;
            s.pending.drain().map(|(_, tx)| tx).collect()
        };
        for tx in drained {
            let _ = tx.send(Err(WorkerTransportError::AlreadyStopped));
        }
        self.subprocess.stop(force).await;
    }
}

fn handle_incoming_line(
    line: &str,
    state: &Arc<Mutex<ClientState>>,
    on_notification: Option<&NotificationCallback>,
    on_server_request: Option<&ServerRequestCallback>,
) {
    let Ok(val) = serde_json::from_str::<Value>(line) else {
        return;
    };
    let Some(obj) = val.as_object() else {
        return;
    };

    let method = obj.get("method").and_then(Value::as_str);
    let rpc_id = obj.get("id").and_then(JsonRpcId::from_value);

    // Server-initiated request (has both `id` and `method`).
    if let (Some(id), Some(method)) = (rpc_id.clone(), method) {
        let params = obj.get("params").cloned().unwrap_or_else(|| json!({}));
        if let Some(cb) = on_server_request {
            cb(id, method.to_string(), params);
        }
        return;
    }

    // Server notification (has `method`, no `id`).
    if let Some(method) = method {
        let params = obj.get("params").cloned().unwrap_or_else(|| json!({}));
        if let Some(cb) = on_notification {
            cb(method.to_string(), params);
        }
        return;
    }

    // Response to a pending client request (has `id`, no `method`).
    if let Some(id) = rpc_id {
        let key = id.id_key();
        let tx = state.lock().unwrap().pending.remove(&key);
        if let Some(tx) = tx {
            if let Some(err_obj) = obj.get("error").and_then(Value::as_object) {
                let code = err_obj.get("code").and_then(Value::as_i64).unwrap_or(-32000);
                let msg = err_obj
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("JSON-RPC error");
                let _ = tx.send(Err(WorkerTransportError::ProtocolError(format!(
                    "[{code}] {msg}"
                ))));
            } else {
                let result = obj.get("result").cloned().unwrap_or_else(|| json!({}));
                let _ = tx.send(Ok(result));
            }
        }
    }
}
