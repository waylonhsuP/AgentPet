use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::PathBuf;
use thiserror::Error;
use uuid::Uuid;

/// Cross-platform resolution of the current user's home directory
/// (`HOME` on Unix/macOS, `USERPROFILE` or `HOMEDRIVE`+`HOMEPATH` on Windows).
pub fn user_home_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Ok(profile) = std::env::var("USERPROFILE") {
            let trimmed = profile.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
        if let (Ok(drive), Ok(path)) = (std::env::var("HOMEDRIVE"), std::env::var("HOMEPATH")) {
            let combined = format!("{drive}{path}");
            if !combined.trim().is_empty() {
                return PathBuf::from(combined);
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            if !home.trim().is_empty() {
                return PathBuf::from(home);
            }
        }
        PathBuf::from(".")
    }
    #[cfg(not(target_os = "windows"))]
    {
        if let Ok(home) = std::env::var("HOME") {
            let trimmed = home.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
        PathBuf::from(".")
    }
}

/// Expands a leading `~/` or `~\` to the user's home directory.
pub fn expand_tilde(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed == "~" {
        return user_home_dir().to_string_lossy().into_owned();
    }
    if let Some(rest) = trimmed.strip_prefix("~/").or_else(|| trimmed.strip_prefix("~\\")) {
        return user_home_dir().join(rest).to_string_lossy().into_owned();
    }
    trimmed.to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentState {
    Working,
    Waiting,
    Idle,
}

impl AgentState {
    pub fn as_str(&self) -> &'static str {
        match self {
            AgentState::Working => "working",
            AgentState::Waiting => "waiting",
            AgentState::Idle => "idle",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentTheme {
    Claude,
    Codex,
    Agy,
    Generic,
}

impl AgentTheme {
    pub fn for_provider(provider_id: &str) -> Self {
        match provider_id.to_lowercase().as_str() {
            "claude" => Self::Claude,
            "codex" => Self::Codex,
            "agy" => Self::Agy,
            _ => Self::Generic,
        }
    }
}

pub fn cli_display_name(provider_id: &str) -> String {
    match provider_id.to_lowercase().as_str() {
        "claude" => "Claude Code".to_string(),
        "codex" => "Codex CLI".to_string(),
        "agy" => "Antigravity (agy)".to_string(),
        other => other.to_string(),
    }
}

pub fn project_label_for_cwd(cwd: Option<&str>, fallback_pid: i32) -> String {
    if let Some(raw) = cwd {
        let trimmed = raw.trim().trim_end_matches(['/', '\\']);
        if !trimmed.is_empty() {
            if let Some(name) = std::path::Path::new(trimmed)
                .file_name()
                .and_then(|n| n.to_str())
            {
                if !name.is_empty() {
                    return name.to_string();
                }
            }
            return trimmed.to_string();
        }
    }
    format!("PID {fallback_pid}")
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentInstance {
    pub pid: i32,
    pub provider_id: String,
    pub cli_display_name: String,
    pub theme: AgentTheme,
    pub cwd: Option<String>,
    pub project_label: String,
    pub state: AgentState,
    pub status_detail: String,
    pub status_source: String,
    pub last_activity: Option<DateTime<Utc>>,
    pub started_at: Option<DateTime<Utc>>,
    pub launch_args: String,
}

impl AgentInstance {
    pub fn id(&self) -> String {
        format!("{}-{}", self.provider_id, self.pid)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApprovalRequest {
    pub id: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    pub detail: String,
    #[serde(default = "default_true")]
    pub is_interactive: bool,
    #[serde(default = "Utc::now")]
    pub created_at: DateTime<Utc>,
}

fn default_true() -> bool {
    true
}

impl ApprovalRequest {
    pub fn new(
        id: impl Into<String>,
        title: impl Into<String>,
        tool_name: Option<String>,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            title: title.into(),
            tool_name,
            detail: detail.into(),
            is_interactive: true,
            created_at: Utc::now(),
        }
    }

    pub fn non_interactive(
        id: impl Into<String>,
        title: impl Into<String>,
        tool_name: Option<String>,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            title: title.into(),
            tool_name,
            detail: detail.into(),
            is_interactive: false,
            created_at: Utc::now(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkerEvent {
    SessionReady {
        session_id: String,
        transcript_path: Option<String>,
    },
    StateChanged(AgentState),
    AssistantDelta(String),
    AssistantMessage(String),
    ToolActivity {
        name: String,
        summary: String,
    },
    ApprovalRequired(ApprovalRequest),
    TurnCompleted {
        result: String,
    },
    Exited {
        exit_code: i32,
    },
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum WorkerTransportError {
    #[error("找不到 `{0}` 指令，請確認已安裝於 PATH 中。")]
    ExecutableNotFound(String),
    #[error("工作目錄不存在或無法存取：{0}")]
    InvalidDirectory(String),
    #[error("Worker 尚未啟動。")]
    NotStarted,
    #[error("Worker 已經結束。")]
    AlreadyStopped,
    #[error("協定通訊錯誤：{0}")]
    ProtocolError(String),
    #[error("等待 Worker 回應逾時：{0}")]
    Timeout(String),
    #[error("找不到待處理的核准請求：{0}")]
    ApprovalNotPending(String),
    #[error("不支援的操作：{0}")]
    UnsupportedOperation(String),
    #[error("請求已取消")]
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum AgentPermissionMode {
    #[default]
    Ask,
    AcceptEdits,
    /// Claude Code auto mode (`--permission-mode auto`): a classifier vets each action. Claude only.
    Auto,
    BypassAll,
}

impl AgentPermissionMode {
    pub const ALL: &'static [AgentPermissionMode] = &[
        AgentPermissionMode::Ask,
        AgentPermissionMode::AcceptEdits,
        AgentPermissionMode::Auto,
        AgentPermissionMode::BypassAll,
    ];

    /// Permission modes offered for `provider_id`; `Auto` has no Codex / agy equivalent.
    pub fn options_for_provider(provider_id: &str) -> Vec<AgentPermissionMode> {
        if provider_id.eq_ignore_ascii_case("claude") {
            Self::ALL.to_vec()
        } else {
            Self::ALL
                .iter()
                .copied()
                .filter(|m| *m != AgentPermissionMode::Auto)
                .collect()
        }
    }

    pub fn claude_permission_mode_value(&self) -> &'static str {
        match self {
            AgentPermissionMode::Ask => "default",
            AgentPermissionMode::AcceptEdits => "acceptEdits",
            AgentPermissionMode::Auto => "auto",
            AgentPermissionMode::BypassAll => "bypassPermissions",
        }
    }

    /// Strict whitelist of non-destructive file-editing tools auto-approved in `AcceptEdits` mode.
    /// Explicitly rejects destructive tools such as `delete_file`, `remove_file`, or shell commands.
    pub fn is_edit_only_tool(raw_name: Option<&str>) -> bool {
        let Some(raw) = raw_name else {
            return false;
        };
        let lower = raw.trim().to_lowercase();
        if lower.is_empty() {
            return false;
        }
        if lower.contains("delete")
            || lower.contains("remove")
            || lower.contains("unlink")
            || lower.contains("rm ")
        {
            return false;
        }
        matches!(
            lower.as_str(),
            "edit"
                | "write"
                | "multiedit"
                | "notebookedit"
                | "edit_file"
                | "write_file"
                | "create_file"
                | "patch_file"
                | "apply_patch"
                | "filechange"
                | "file_change"
                | "replace_file_content"
                | "multi_replace_file_content"
                | "write_to_file"
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ChatRole {
    User,
    Assistant,
    Tool,
    System,
}

impl ChatRole {
    pub fn as_str(&self) -> &'static str {
        match self {
            ChatRole::User => "user",
            ChatRole::Assistant => "assistant",
            ChatRole::Tool => "tool",
            ChatRole::System => "system",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatMessage {
    pub id: String,
    pub role: ChatRole,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<DateTime<Utc>>,
}

impl ChatMessage {
    pub fn new(
        role: ChatRole,
        text: impl Into<String>,
        tool_name: Option<String>,
        timestamp: Option<DateTime<Utc>>,
    ) -> Self {
        Self {
            id: Uuid::new_v4().to_string(),
            role,
            text: text.into(),
            tool_name,
            timestamp,
        }
    }

    pub fn with_id(
        id: impl Into<String>,
        role: ChatRole,
        text: impl Into<String>,
        tool_name: Option<String>,
        timestamp: Option<DateTime<Utc>>,
    ) -> Self {
        Self {
            id: id.into(),
            role,
            text: text.into(),
            tool_name,
            timestamp,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatSessionHistory {
    pub session_id: Option<String>,
    pub transcript_path: Option<String>,
    pub messages: Vec<ChatMessage>,
    pub current_model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManagedSessionSummary {
    pub pid: i32,
    pub session_id: String,
    pub provider_id: String,
    pub directory_path: String,
    pub owner_pid: Option<i32>,
    pub cli_session_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HookEvent {
    pub pid: Option<i32>,
    pub provider_id: Option<String>,
    pub cwd: Option<String>,
    pub state: AgentState,
    pub detail: Option<String>,
    pub ttl_seconds: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessEntry {
    pub pid: i32,
    pub comm: String,
    pub args: String,
    pub started_at: Option<DateTime<Utc>>,
}

impl ProcessEntry {
    pub fn comm_basename(&self) -> String {
        let lower = self.comm.to_lowercase();
        let base = lower
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or(&lower);
        base.strip_suffix(".exe").unwrap_or(base).to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessTreeNode {
    pub pid: i32,
    pub ppid: i32,
    pub comm: String,
    pub args: String,
}

impl ProcessTreeNode {
    pub fn comm_basename(&self) -> String {
        let lower = self.comm.to_lowercase();
        let base = lower
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or(&lower);
        base.strip_suffix(".exe").unwrap_or(base).to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResumableSessionSummary {
    pub id: String,
    pub provider_id: String,
    pub cwd: String,
    pub title: String,
    pub last_message_preview: Option<String>,
    pub updated_at: DateTime<Utc>,
    pub transcript_path: String,
    pub is_active_in_other_agent: bool,
    pub is_current_session: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentModelOption {
    pub id: String,
    pub label: String,
    pub detail: String,
}

impl AgentModelOption {
    pub fn new(id: &str, label: &str, detail: &str) -> Self {
        Self {
            id: id.to_string(),
            label: label.to_string(),
            detail: detail.to_string(),
        }
    }

    pub fn is_default(&self) -> bool {
        self.id.is_empty()
    }
}

pub struct AgentModelCatalog;

impl AgentModelCatalog {
    pub fn presets(provider_id: &str) -> Vec<AgentModelOption> {
        match provider_id.to_lowercase().as_str() {
            "claude" => vec![
                AgentModelOption::new("", "預設", "CLI 預設模型"),
                AgentModelOption::new("opus", "Opus", "最強推理 / 複雜架構"),
                AgentModelOption::new("sonnet", "Sonnet", "日常開發主力（平衡）"),
                AgentModelOption::new("haiku", "Haiku", "極速輕量任務"),
                AgentModelOption::new("opusplan", "Opus Plan", "規劃用 Opus、執行用 Sonnet"),
            ],
            "codex" => vec![
                AgentModelOption::new("", "預設", "CLI 預設模型"),
                AgentModelOption::new("gpt-5.4", "gpt-5.4", "最新旗艦模型"),
                AgentModelOption::new("gpt-5.3-codex", "gpt-5.3-codex", "Codex 專用主力"),
                AgentModelOption::new("gpt-5.2-codex", "gpt-5.2-codex", "穩定程式模型"),
                AgentModelOption::new("gpt-5.1-codex-mini", "codex-mini", "快速輕量"),
                AgentModelOption::new("o3", "o3", "高強度推理"),
                AgentModelOption::new("o4-mini", "o4-mini", "快速推理"),
            ],
            "agy" => vec![
                AgentModelOption::new("", "預設", "CLI 預設模型"),
                AgentModelOption::new("pro", "Pro", "深度推理與重構"),
                AgentModelOption::new("flash", "Flash", "快速均衡"),
                AgentModelOption::new("flash-lite", "Flash Lite", "極速輕量"),
            ],
            _ => vec![AgentModelOption::new("", "預設", "CLI 預設模型")],
        }
    }

    pub fn launch_arguments(provider_id: &str, model: Option<&str>) -> Vec<String> {
        let Some(trimmed) = model.map(str::trim).filter(|s| !s.is_empty()) else {
            return Vec::new();
        };
        if provider_id.eq_ignore_ascii_case("codex") {
            vec!["-m".to_string(), trimmed.to_string()]
        } else {
            vec!["--model".to_string(), trimmed.to_string()]
        }
    }

    pub fn interactive_resume_launch_arguments(
        provider_id: &str,
        session_id: Option<&str>,
        model: Option<&str>,
    ) -> Vec<String> {
        let valid_sid = session_id.map(str::trim).filter(|s| !s.is_empty());
        let model_args = Self::launch_arguments(provider_id, model);
        if provider_id.eq_ignore_ascii_case("codex") {
            let mut out = model_args;
            if let Some(sid) = valid_sid {
                out.push("resume".to_string());
                out.push(sid.to_string());
            }
            out
        } else {
            let mut out = Vec::new();
            if let Some(sid) = valid_sid {
                out.push("--resume".to_string());
                out.push(sid.to_string());
            }
            out.extend(model_args);
            out
        }
    }

    pub fn short_display_name(raw_model: Option<&str>) -> Option<String> {
        let raw = raw_model?.trim();
        if raw.is_empty() {
            return None;
        }
        let mut cleaned = raw.strip_prefix("claude-").unwrap_or(raw);
        if cleaned.len() > 9 {
            let split_idx = cleaned.len() - 9;
            if cleaned.is_char_boundary(split_idx) {
                let suffix = &cleaned[split_idx..];
                if let Some(digits) = suffix.strip_prefix('-') {
                    if digits.len() == 8 && digits.bytes().all(|b| b.is_ascii_digit()) {
                        cleaned = &cleaned[..split_idx];
                    }
                }
            }
        }
        Some(cleaned.to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SlashCommandDecision {
    Allow,
    RouteToModelSwitch { model: Option<String> },
    RouteToSessionResume { session_id: Option<String> },
    BlockInteractiveTui { command: String },
}

pub struct SlashCommandGuard;

impl SlashCommandGuard {
    const BLOCKED: &'static [&'static str] = &[
        "/config",
        "/mcp",
        "/permissions",
        "/login",
        "/logout",
        "/vim",
        "/hooks",
        "/theme",
        "/help",
        "/status",
        "/init",
        "/exit",
        "/quit",
        "/agents",
        "/memory",
        "/terminal-setup",
        "/doctor",
        "/review",
        "/usage",
        "/stats",
        "/cost",
        "/context",
        "/plugins",
        "/plugin",
        "/tasks",
        "/bashes",
        "/export",
        "/rename",
        "/rewind",
        "/upgrade",
        "/extra-usage",
        "/rate-limit-options",
        "/ide",
        "/add-dir",
        "/release-notes",
        "/bug",
        "/feedback",
        "/output-style",
        "/statusline",
        "/privacy-settings",
        "/keybindings",
        "/sandbox",
        "/diff",
        "/copy",
        "/teleport",
        "/remote-control",
        "/desktop",
        "/chrome",
        "/mobile",
        "/voice",
        "/insights",
        "/color",
        "/effort",
    ];

    pub fn evaluate(raw_input: &str) -> SlashCommandDecision {
        let trimmed = raw_input.trim();
        if !trimmed.starts_with('/') {
            return SlashCommandDecision::Allow;
        }
        let mut parts = trimmed.splitn(2, char::is_whitespace);
        let Some(first_raw) = parts.next() else {
            return SlashCommandDecision::Allow;
        };
        let first = first_raw.to_lowercase();
        let rest = parts.next().map(str::trim).unwrap_or("");
        if first == "/model" {
            return SlashCommandDecision::RouteToModelSwitch {
                model: (!rest.is_empty()).then(|| rest.to_string()),
            };
        }
        if first == "/resume" {
            return SlashCommandDecision::RouteToSessionResume {
                session_id: (!rest.is_empty()).then(|| rest.to_string()),
            };
        }
        let blocked: HashSet<&str> = Self::BLOCKED.iter().copied().collect();
        if blocked.contains(first.as_str()) {
            SlashCommandDecision::BlockInteractiveTui { command: first }
        } else {
            SlashCommandDecision::Allow
        }
    }
}
