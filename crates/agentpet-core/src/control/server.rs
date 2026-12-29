use crate::control::dtos::{SendRequest, SpawnRequest, WaitRequest};
use crate::control::service::{AgentControlService, ControlResponse};
use crate::control::token_store::ControlTokenStore;
use crate::hooks::HookSessionRegistry;
use crate::models::HookEvent;
use axum::body::Bytes;
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use chrono::Utc;
use serde::Deserialize;
use serde_json::json;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

pub type HookEventCallback = Arc<dyn Fn(HookEvent) + Send + Sync>;

pub struct LocalControlServerConfig {
    /// Listening port on `127.0.0.1` (`0` binds an ephemeral OS port for testing).
    pub http_port: u16,
    /// Optional path to write the random 32-byte hex Bearer token file.
    pub control_token_path: Option<PathBuf>,
    /// Optional fixed Bearer token (if `None`, generates a cryptographically random 32-byte hex token).
    pub control_token: Option<String>,
}

impl Default for LocalControlServerConfig {
    fn default() -> Self {
        let port = std::env::var("AGENTPET_HTTP_PORT")
            .ok()
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(17890);
        let token_path = std::env::var("AGENTPET_CONTROL_TOKEN_PATH")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(ControlTokenStore::default_token_path);
        Self {
            http_port: port,
            control_token_path: Some(token_path),
            control_token: None,
        }
    }
}

#[derive(Clone)]
struct ServerState {
    control_service: Arc<AgentControlService>,
    hook_registry: Arc<HookSessionRegistry>,
    bearer_token: String,
    on_event: Option<HookEventCallback>,
}

/// Localhost-only (`127.0.0.1`) HTTP server hosting both unauthenticated Hook endpoints
/// (`/health`, `/event`, `/hooks/claude`, `/hooks/agy`) and Bearer-token-protected
/// multi-agent orchestration endpoints (`/agents*`).
pub struct LocalControlServer {
    bound_port: u16,
    active_token: String,
    token_file_written: Option<PathBuf>,
    shutdown_tx: Option<oneshot::Sender<()>>,
    server_task: Option<JoinHandle<()>>,
}

impl LocalControlServer {
    pub async fn start(
        config: LocalControlServerConfig,
        control_service: Arc<AgentControlService>,
        hook_registry: Arc<HookSessionRegistry>,
        on_event: Option<HookEventCallback>,
    ) -> std::io::Result<Self> {
        let token = config
            .control_token
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(|| ControlTokenStore::generate_token(32));

        let mut token_file_written = None;
        if let Some(ref path) = config.control_token_path {
            ControlTokenStore::write_token(&token, path)?;
            token_file_written = Some(path.clone());
        }

        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, config.http_port));
        let listener = match TcpListener::bind(addr).await {
            Ok(l) => l,
            Err(err) => {
                if let Some(ref path) = token_file_written {
                    ControlTokenStore::remove_token(path, Some(&token));
                }
                return Err(err);
            }
        };
        let bound_port = listener.local_addr()?.port();

        let state = ServerState {
            control_service,
            hook_registry,
            bearer_token: token.clone(),
            on_event,
        };

        let app = build_router(state);
        let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();

        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app)
                .with_graceful_shutdown(async move {
                    let _ = shutdown_rx.await;
                })
                .await;
        });

        Ok(Self {
            bound_port,
            active_token: token,
            token_file_written,
            shutdown_tx: Some(shutdown_tx),
            server_task: Some(server_task),
        })
    }

    pub fn bound_port(&self) -> u16 {
        self.bound_port
    }

    pub fn active_token(&self) -> &str {
        &self.active_token
    }

    pub async fn stop(mut self) {
        self.cleanup_token();
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        if let Some(task) = self.server_task.take() {
            let _ = task.await;
        }
    }

    fn cleanup_token(&mut self) {
        if let Some(path) = self.token_file_written.take() {
            ControlTokenStore::remove_token(&path, Some(&self.active_token));
        }
    }
}

impl Drop for LocalControlServer {
    fn drop(&mut self) {
        self.cleanup_token();
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        if let Some(task) = self.server_task.take() {
            task.abort();
        }
    }
}

fn build_router(state: ServerState) -> Router {
    Router::new()
        // Unauthenticated health & hook endpoints (backward-compatible)
        .route("/health", get(handle_health))
        .route("/event", post(handle_event))
        .route("/hooks/claude", post(handle_claude_hook))
        .route("/hooks/agy", post(handle_agy_hook))
        // Bearer-protected control-plane endpoints
        .route("/agents", get(handle_list_agents))
        .route("/agents/spawn", post(handle_spawn_agent))
        .route("/agents/wait", post(handle_wait_agents_multi))
        .route("/agents/{pid}/send", post(handle_send_to_agent))
        .route("/agents/{pid}/output", get(handle_read_output))
        .route("/agents/{pid}/wait", post(handle_wait_agents_single))
        .route("/agents/{pid}", delete(handle_delete_agent))
        .with_state(state)
}

fn into_axum_response(resp: ControlResponse) -> Response {
    (resp.status, Json(resp.body)).into_response()
}

fn verify_bearer(headers: &HeaderMap, expected: &str) -> Result<(), Response> {
    let raw = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .map(str::trim);
    if let Some(auth) = raw {
        if let Some(rest) = auth
            .strip_prefix("Bearer ")
            .or_else(|| auth.strip_prefix("bearer "))
        {
            if ControlTokenStore::constant_time_eq(rest.trim(), expected) {
                return Ok(());
            }
        }
    }
    Err(into_axum_response(ControlResponse::error(
        StatusCode::UNAUTHORIZED,
        "unauthorized",
        Some("Missing or invalid Bearer token".to_string()),
    )))
}

fn parse_header_caller_pid(headers: &HeaderMap) -> Option<i32> {
    headers
        .get("x-agentpet-caller-pid")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<i32>().ok())
        .filter(|&p| p > 1)
}

async fn handle_health() -> impl IntoResponse {
    (StatusCode::OK, Json(json!({"ok": true})))
}

async fn handle_event(State(state): State<ServerState>, body: Bytes) -> impl IntoResponse {
    match serde_json::from_slice::<HookEvent>(&body) {
        Ok(ev) => {
            if let Some(ref cb) = state.on_event {
                cb(ev);
            }
            (StatusCode::OK, Json(json!({"ok": true})))
        }
        Err(_) => (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "invalid_event_json"})),
        ),
    }
}

async fn handle_claude_hook(
    State(state): State<ServerState>,
    headers: HeaderMap,
    body: Bytes,
) -> impl IntoResponse {
    let caller_pid = parse_header_caller_pid(&headers);
    let (binding, event) = state
        .hook_registry
        .ingest_claude_hook(&body, caller_pid, Utc::now());
    if let Some(ev) = event {
        if let Some(ref cb) = state.on_event {
            cb(ev);
        }
    }
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "sessionId": binding.map(|b| b.session_id),
        })),
    )
}

async fn handle_agy_hook(
    State(state): State<ServerState>,
    headers: HeaderMap,
    body: Bytes,
) -> impl IntoResponse {
    let caller_pid = parse_header_caller_pid(&headers);
    let (binding, event) = state
        .hook_registry
        .ingest_agy_hook(&body, caller_pid, Utc::now());
    if let Some(ev) = event {
        if let Some(ref cb) = state.on_event {
            cb(ev);
        }
    }
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "sessionId": binding.map(|b| b.session_id),
        })),
    )
}

async fn handle_list_agents(State(state): State<ServerState>, headers: HeaderMap) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    into_axum_response(state.control_service.handle_list_agents())
}

async fn handle_spawn_agent(
    State(state): State<ServerState>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    let parsed: SpawnRequest = match serde_json::from_slice(&body) {
        Ok(req) => req,
        Err(_) => {
            return into_axum_response(ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_json",
                Some("Invalid spawn request JSON body".to_string()),
            ));
        }
    };
    let caller_pid = parse_header_caller_pid(&headers);
    into_axum_response(
        state
            .control_service
            .handle_spawn_agent(parsed, caller_pid)
            .await,
    )
}

async fn handle_send_to_agent(
    State(state): State<ServerState>,
    headers: HeaderMap,
    AxumPath(pid_raw): AxumPath<String>,
    body: Bytes,
) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    let Ok(pid) = pid_raw.parse::<i32>() else {
        return into_axum_response(ControlResponse::error(
            StatusCode::BAD_REQUEST,
            "invalid_pid",
            Some("Invalid target PID".to_string()),
        ));
    };
    let parsed: SendRequest = match serde_json::from_slice(&body) {
        Ok(req) => req,
        Err(_) => {
            return into_axum_response(ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_json",
                Some("Invalid JSON body; expected {\"text\": \"...\"}".to_string()),
            ));
        }
    };
    let caller_pid = parse_header_caller_pid(&headers);
    into_axum_response(
        state
            .control_service
            .handle_send_to_agent(pid, parsed, caller_pid)
            .await,
    )
}

#[derive(Debug, Deserialize)]
struct OutputQuery {
    limit: Option<usize>,
    #[allow(dead_code)]
    #[serde(rename = "includeScreen")]
    include_screen: Option<String>,
}

async fn handle_read_output(
    State(state): State<ServerState>,
    headers: HeaderMap,
    AxumPath(pid_raw): AxumPath<String>,
    Query(query): Query<OutputQuery>,
) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    let Ok(pid) = pid_raw.parse::<i32>() else {
        return into_axum_response(ControlResponse::error(
            StatusCode::BAD_REQUEST,
            "invalid_pid",
            Some("Invalid target PID".to_string()),
        ));
    };
    into_axum_response(state.control_service.handle_read_output(pid, query.limit))
}

async fn handle_wait_agents_multi(
    State(state): State<ServerState>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    let parsed = match parse_optional_wait(&body) {
        Ok(req) => req,
        Err(resp) => return into_axum_response(resp),
    };
    into_axum_response(state.control_service.handle_wait_agents(parsed, None).await)
}

async fn handle_wait_agents_single(
    State(state): State<ServerState>,
    headers: HeaderMap,
    AxumPath(pid_raw): AxumPath<String>,
    body: Bytes,
) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    let Ok(pid) = pid_raw.parse::<i32>() else {
        return into_axum_response(ControlResponse::error(
            StatusCode::BAD_REQUEST,
            "invalid_pid",
            Some("Invalid target PID".to_string()),
        ));
    };
    let parsed = match parse_optional_wait(&body) {
        Ok(req) => req,
        Err(resp) => return into_axum_response(resp),
    };
    into_axum_response(
        state
            .control_service
            .handle_wait_agents(parsed, Some(pid))
            .await,
    )
}

#[derive(Debug, Deserialize)]
struct DeleteQuery {
    force: Option<String>,
}

async fn handle_delete_agent(
    State(state): State<ServerState>,
    headers: HeaderMap,
    AxumPath(pid_raw): AxumPath<String>,
    Query(query): Query<DeleteQuery>,
) -> Response {
    if let Err(unauth) = verify_bearer(&headers, &state.bearer_token) {
        return unauth;
    }
    let Ok(pid) = pid_raw.parse::<i32>() else {
        return into_axum_response(ControlResponse::error(
            StatusCode::BAD_REQUEST,
            "invalid_pid",
            Some("Invalid target PID".to_string()),
        ));
    };
    let force = parse_bool_query(query.force.as_deref(), false);
    let caller_pid = parse_header_caller_pid(&headers);
    into_axum_response(
        state
            .control_service
            .handle_delete_agent(pid, force, caller_pid)
            .await,
    )
}

fn parse_optional_wait(body: &[u8]) -> Result<Option<WaitRequest>, ControlResponse> {
    if body.is_empty() {
        return Ok(None);
    }
    serde_json::from_slice::<WaitRequest>(body)
        .map(Some)
        .map_err(|_| {
            ControlResponse::error(
                StatusCode::BAD_REQUEST,
                "invalid_json",
                Some("Invalid wait request JSON body".to_string()),
            )
        })
}

fn parse_bool_query(value: Option<&str>, default_val: bool) -> bool {
    match value.map(|s| s.trim().to_lowercase()).as_deref() {
        Some("1" | "true" | "yes" | "on") => true,
        Some("0" | "false" | "no" | "off") => false,
        _ => default_val,
    }
}
