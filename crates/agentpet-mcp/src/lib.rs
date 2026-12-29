use agentpet_core::control::ControlTokenStore;
use reqwest::{Client, Method};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::time::Duration;

const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2024-11-05", "2025-03-26", "2025-06-18"];

#[derive(Debug, Clone)]
pub struct ControlClientConfig {
    pub port: u16,
    pub token_path: PathBuf,
    pub caller_pid: i32,
}

impl ControlClientConfig {
    pub fn from_env() -> Self {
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
            port,
            token_path,
            caller_pid: std::process::id() as i32,
        }
    }
}

#[derive(Debug, Clone)]
pub struct ToolCallOutcome {
    pub is_error: bool,
    pub text: String,
}

pub struct ControlHttpClient {
    config: ControlClientConfig,
    http: Client,
}

impl ControlHttpClient {
    pub fn new(config: ControlClientConfig) -> Self {
        let http = Client::builder()
            .no_proxy()
            .build()
            .expect("failed to build reqwest HTTP client");
        Self { config, http }
    }

    pub async fn request(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        timeout: Duration,
    ) -> ToolCallOutcome {
        let Some(token) = ControlTokenStore::read_token(&self.config.token_path) else {
            return ToolCallOutcome {
                is_error: true,
                text: format!(
                    "AgentPet control token not found at {}. Please start AgentPet first so it creates the local control token.",
                    self.config.token_path.display()
                ),
            };
        };

        let url = format!("http://127.0.0.1:{}{}", self.config.port, path);
        let mut req = self
            .http
            .request(method, &url)
            .timeout(timeout)
            .header("Authorization", format!("Bearer {token}"))
            .header("X-AgentPet-Caller-PID", self.config.caller_pid.to_string())
            .header("Accept", "application/json");

        if let Some(payload) = body {
            req = req.json(&payload);
        }

        let resp = match req.send().await {
            Ok(r) => r,
            Err(err) => {
                if err.is_connect() {
                    return ToolCallOutcome {
                        is_error: true,
                        text: format!(
                            "Cannot connect to AgentPet at http://127.0.0.1:{}. Please make sure the AgentPet app is running.",
                            self.config.port
                        ),
                    };
                }
                return ToolCallOutcome {
                    is_error: true,
                    text: format!("HTTP request to AgentPet failed: {err}"),
                };
            }
        };

        let status = resp.status().as_u16();
        let bytes = resp.bytes().await.unwrap_or_default();
        let formatted = format_json_or_text(&bytes);

        if (200..300).contains(&status) {
            return ToolCallOutcome {
                is_error: false,
                text: formatted,
            };
        }

        if status == 401 {
            return ToolCallOutcome {
                is_error: true,
                text: format!(
                    "AgentPet rejected authentication (HTTP 401). Token at {} may be stale—verify AgentPet is running. Details: {}",
                    self.config.token_path.display(),
                    formatted
                ),
            };
        }

        ToolCallOutcome {
            is_error: true,
            text: format!("AgentPet returned HTTP {status}: {formatted}"),
        }
    }
}

fn format_json_or_text(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return "{}".to_string();
    }
    if let Ok(val) = serde_json::from_slice::<Value>(bytes) {
        if let Ok(pretty) = serde_json::to_string_pretty(&val) {
            return pretty;
        }
    }
    String::from_utf8_lossy(bytes).into_owned()
}

/// Pure JSON-RPC 2.0 MCP server bridging stdio requests to AgentPet's local HTTP control plane.
pub struct McpServer {
    client: ControlHttpClient,
}

impl McpServer {
    pub fn new(config: ControlClientConfig) -> Self {
        Self {
            client: ControlHttpClient::new(config),
        }
    }

    /// Processes a single NDJSON line from stdin and returns an optional JSON-RPC response frame.
    /// Notifications (no `id`) return `None`.
    pub async fn handle_line(&self, line: &str) -> Option<Value> {
        let parsed: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(_) => {
                return Some(error_frame(Value::Null, -32700, "Parse error: invalid JSON"));
            }
        };
        let Some(obj) = parsed.as_object() else {
            return Some(error_frame(
                Value::Null,
                -32600,
                "Invalid Request: expected JSON object",
            ));
        };

        let has_id = obj.contains_key("id");
        let id = obj.get("id").cloned().unwrap_or(Value::Null);

        let Some(method) = obj
            .get("method")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            return has_id.then(|| error_frame(id, -32600, "Invalid Request: missing method"));
        };

        // JSON-RPC notifications have no "id" and must never receive a response.
        if !has_id {
            return None;
        }

        let params = obj.get("params").cloned().unwrap_or_else(|| json!({}));

        match method {
            "initialize" => {
                let requested = params.get("protocolVersion").and_then(Value::as_str);
                let negotiated = requested
                    .filter(|v| SUPPORTED_PROTOCOL_VERSIONS.contains(v))
                    .unwrap_or("2024-11-05");
                Some(result_frame(
                    id,
                    json!({
                        "protocolVersion": negotiated,
                        "capabilities": {
                            "tools": {}
                        },
                        "serverInfo": {
                            "name": "AgentPetMCP",
                            "version": "1.0.0"
                        }
                    }),
                ))
            }
            "ping" => Some(result_frame(id, json!({}))),
            "tools/list" => Some(result_frame(id, json!({ "tools": Self::tool_definitions() }))),
            "tools/call" => Some(self.handle_tool_call(id, &params).await),
            other => Some(error_frame(id, -32601, &format!("Method not found: {other}"))),
        }
    }

    async fn handle_tool_call(&self, id: Value, params: &Value) -> Value {
        let Some(name) = params
            .get("name")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            return error_frame(id, -32602, "Invalid params: missing tool name");
        };
        let empty_map = serde_json::Map::new();
        let args = params
            .get("arguments")
            .and_then(Value::as_object)
            .unwrap_or(&empty_map);

        let outcome = match name {
            "list_agents" => {
                self.client
                    .request(Method::GET, "/agents", None, Duration::from_secs(20))
                    .await
            }
            "spawn_agent" => {
                let Some(provider_id) = str_arg(args, "providerId").filter(|s| !s.is_empty()) else {
                    return tool_result_frame(
                        id,
                        true,
                        "Missing required parameter: providerId (claude | codex | agy)",
                    );
                };
                let Some(dir_path) = str_arg(args, "directoryPath").filter(|s| !s.is_empty()) else {
                    return tool_result_frame(id, true, "Missing required parameter: directoryPath");
                };
                let mut body = serde_json::Map::new();
                body.insert("providerId".to_string(), json!(provider_id));
                body.insert("directoryPath".to_string(), json!(dir_path));
                if let Some(model) = str_arg(args, "model").filter(|s| !s.is_empty()) {
                    body.insert("model".to_string(), json!(model));
                }
                if let Some(prompt) = str_arg(args, "initialPrompt").filter(|s| !s.is_empty()) {
                    body.insert("initialPrompt".to_string(), json!(prompt));
                }
                self.client
                    .request(
                        Method::POST,
                        "/agents/spawn",
                        Some(Value::Object(body)),
                        Duration::from_secs(30),
                    )
                    .await
            }
            "send_to_agent" => {
                let Some(pid) = i64_arg(args, "pid").filter(|&p| p > 1) else {
                    return tool_result_frame(
                        id,
                        true,
                        "Missing or invalid required parameter: pid",
                    );
                };
                let Some(text) = str_arg(args, "text").filter(|s| !s.trim().is_empty()) else {
                    return tool_result_frame(
                        id,
                        true,
                        "Missing or empty required parameter: text",
                    );
                };
                self.client
                    .request(
                        Method::POST,
                        &format!("/agents/{pid}/send"),
                        Some(json!({ "text": text })),
                        Duration::from_secs(20),
                    )
                    .await
            }
            "read_agent_output" => {
                let Some(pid) = i64_arg(args, "pid").filter(|&p| p > 1) else {
                    return tool_result_frame(
                        id,
                        true,
                        "Missing or invalid required parameter: pid",
                    );
                };
                let limit = i64_arg(args, "limit").unwrap_or(15).clamp(1, 200);
                let include_screen = bool_arg(args, "includeScreen").unwrap_or(true);
                let path = format!(
                    "/agents/{pid}/output?limit={limit}&includeScreen={}",
                    if include_screen { "true" } else { "false" }
                );
                self.client
                    .request(Method::GET, &path, None, Duration::from_secs(20))
                    .await
            }
            "wait_for_agents" => {
                let Some(pids) = i64_array_arg(args, "pids").filter(|v| !v.is_empty()) else {
                    return tool_result_frame(
                        id,
                        true,
                        "Missing or empty required parameter: pids (array of integer PIDs)",
                    );
                };
                let timeout = f64_arg(args, "timeoutSeconds")
                    .unwrap_or(120.0)
                    .clamp(5.0, 300.0);
                let mode = str_arg(args, "mode")
                    .map(|s| s.to_lowercase())
                    .unwrap_or_else(|| "any".to_string());
                if mode != "any" && mode != "all" {
                    return tool_result_frame(
                        id,
                        true,
                        "Invalid parameter: mode must be \"any\" or \"all\"",
                    );
                }
                self.client
                    .request(
                        Method::POST,
                        "/agents/wait",
                        Some(json!({
                            "pids": pids,
                            "timeoutSeconds": timeout,
                            "mode": mode,
                        })),
                        Duration::from_secs_f64(timeout + 15.0),
                    )
                    .await
            }
            "stop_agent" => {
                let Some(pid) = i64_arg(args, "pid").filter(|&p| p > 1) else {
                    return tool_result_frame(
                        id,
                        true,
                        "Missing or invalid required parameter: pid",
                    );
                };
                let force = bool_arg(args, "force").unwrap_or(false);
                let path = if force {
                    format!("/agents/{pid}?force=true")
                } else {
                    format!("/agents/{pid}")
                };
                self.client
                    .request(Method::DELETE, &path, None, Duration::from_secs(15))
                    .await
            }
            other => {
                return error_frame(id, -32602, &format!("Unknown tool: {other}"));
            }
        };

        tool_result_frame(id, outcome.is_error, &outcome.text)
    }

    pub fn tool_definitions() -> Value {
        json!([
            {
                "name": "list_agents",
                "description": "List all live AI CLI agents detected by AgentPet (claude, codex, agy), including PID, provider, working directory, state (working/waiting/waiting_approval/idle), statusDetail, isManagedPTY, isWaitingApproval, ownerPid (present for manager-spawned workers), and lastActivity.",
                "inputSchema": {
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }
            },
            {
                "name": "spawn_agent",
                "description": "Spawn a new structured protocol worker agent (claude stream-json, codex app-server, or agy ACP) managed by AgentPet (max 6 concurrent workers per manager; manually launched agents are unlimited and do not count toward this quota). If initialPrompt is supplied, sends it immediately once the protocol handshake completes; if the worker pauses on permission approval, returns state=waiting_approval without auto-approving so the human can approve in AgentPet's UI.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "providerId": {
                            "type": "string",
                            "enum": ["claude", "codex", "agy"],
                            "description": "Which CLI agent provider to launch."
                        },
                        "directoryPath": {
                            "type": "string",
                            "description": "Absolute path to the project working directory for the worker agent."
                        },
                        "model": {
                            "type": "string",
                            "description": "Optional model identifier override (e.g. sonnet, opus, gpt-5.4, pro)."
                        },
                        "initialPrompt": {
                            "type": "string",
                            "description": "Optional initial task prompt sent once the structured worker is ready."
                        }
                    },
                    "required": ["providerId", "directoryPath"],
                    "additionalProperties": false
                }
            },
            {
                "name": "send_to_agent",
                "description": "Send a text instruction to an active AgentPet-managed structured worker agent. Cannot send to the calling manager agent itself, external terminal sessions, or workers currently waiting for human approval.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "pid": {
                            "type": "integer",
                            "description": "PID of the target worker agent."
                        },
                        "text": {
                            "type": "string",
                            "description": "Instruction or follow-up message to send to the worker."
                        }
                    },
                    "required": ["pid", "text"],
                    "additionalProperties": false
                }
            },
            {
                "name": "read_agent_output",
                "description": "Read recent structured transcript messages (role, text, toolName, timestamp) and pending approval details for a target agent.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "pid": {
                            "type": "integer",
                            "description": "PID of the target agent."
                        },
                        "limit": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 200,
                            "default": 15,
                            "description": "Maximum number of recent transcript messages to return (default 15)."
                        },
                        "includeScreen": {
                            "type": "boolean",
                            "default": true,
                            "description": "Kept for backward compatibility (default true)."
                        }
                    },
                    "required": ["pid"],
                    "additionalProperties": false
                }
            },
            {
                "name": "wait_for_agents",
                "description": "Block efficiently on AgentPet's side until any or all target worker agents finish their turn (completed), require human approval/input (waiting_approval), exit (exited), or time out (timeout). Human-in-the-Loop: when waiting_approval is returned, inform the user to confirm in AgentPet's desktop UI instead of auto-approving.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "pids": {
                            "type": "array",
                            "items": { "type": "integer" },
                            "minItems": 1,
                            "description": "List of target worker PIDs to monitor."
                        },
                        "timeoutSeconds": {
                            "type": "number",
                            "minimum": 5,
                            "maximum": 300,
                            "default": 120,
                            "description": "Maximum seconds to wait (clamped to 5-300, default 120)."
                        },
                        "mode": {
                            "type": "string",
                            "enum": ["any", "all"],
                            "default": "any",
                            "description": "Return as soon as 'any' target reaches a terminal state, or wait for 'all' targets."
                        }
                    },
                    "required": ["pids"],
                    "additionalProperties": false
                }
            },
            {
                "name": "stop_agent",
                "description": "Terminate a structured worker agent spawned by this manager. Workers owned by other managers, manually launched sessions, and external terminal sessions are protected and return HTTP 403 Forbidden.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "pid": {
                            "type": "integer",
                            "description": "PID of the AgentPet-managed worker to stop."
                        },
                        "force": {
                            "type": "boolean",
                            "default": false,
                            "description": "If true, immediately force-terminate instead of graceful shutdown."
                        }
                    },
                    "required": ["pid"],
                    "additionalProperties": false
                }
            }
        ])
    }
}

fn result_frame(id: Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result,
    })
}

fn tool_result_frame(id: Value, is_error: bool, text: &str) -> Value {
    result_frame(
        id,
        json!({
            "content": [{ "type": "text", "text": text }],
            "isError": is_error,
        }),
    )
}

fn error_frame(id: Value, code: i32, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message,
        }
    })
}

fn str_arg<'a>(args: &'a serde_json::Map<String, Value>, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str)
}

fn i64_arg(args: &serde_json::Map<String, Value>, key: &str) -> Option<i64> {
    args.get(key).and_then(Value::as_i64)
}

fn f64_arg(args: &serde_json::Map<String, Value>, key: &str) -> Option<f64> {
    args.get(key).and_then(Value::as_f64)
}

fn bool_arg(args: &serde_json::Map<String, Value>, key: &str) -> Option<bool> {
    args.get(key).and_then(Value::as_bool)
}

fn i64_array_arg(args: &serde_json::Map<String, Value>, key: &str) -> Option<Vec<i64>> {
    let arr = args.get(key)?.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        out.push(item.as_i64()?);
    }
    Some(out)
}
