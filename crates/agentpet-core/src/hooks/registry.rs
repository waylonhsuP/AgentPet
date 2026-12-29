use crate::models::{expand_tilde, AgentState, HookEvent};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;

const DEFAULT_MAX_AGE_SECS: i64 = 7200;

/// Atomic session binding pushed directly by CLI lifecycle hooks (Claude Code / Antigravity).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HookSessionBinding {
    pub provider_id: String,
    pub session_id: String,
    pub transcript_path: Option<String>,
    pub cwd: Option<String>,
    pub pid: Option<i32>,
    pub source: Option<String>,
    pub last_event_name: String,
    pub updated_at: DateTime<Utc>,
}

struct RegistryMaps {
    by_pid: HashMap<i32, HookSessionBinding>,
    by_session_id: HashMap<String, HookSessionBinding>,
    latest_by_provider_and_cwd: HashMap<String, HookSessionBinding>,
}

/// Thread-safe registry tracking exact `session_id` and `transcript_path` bindings reported by
/// Claude Code and Antigravity CLI lifecycle hooks.
pub struct HookSessionRegistry {
    maps: Mutex<RegistryMaps>,
}

impl Default for HookSessionRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl HookSessionRegistry {
    pub fn new() -> Self {
        Self {
            maps: Mutex::new(RegistryMaps {
                by_pid: HashMap::new(),
                by_session_id: HashMap::new(),
                latest_by_provider_and_cwd: HashMap::new(),
            }),
        }
    }

    pub fn clear(&self) {
        let mut m = self.maps.lock().unwrap();
        m.by_pid.clear();
        m.by_session_id.clear();
        m.latest_by_provider_and_cwd.clear();
    }

    pub fn ingest_claude_hook(
        &self,
        data: &[u8],
        caller_pid: Option<i32>,
        now: DateTime<Utc>,
    ) -> (Option<HookSessionBinding>, Option<HookEvent>) {
        let Ok(val) = serde_json::from_slice::<Value>(data) else {
            return (None, None);
        };
        let Some(obj) = val.as_object() else {
            return (None, None);
        };

        let event_name = first_non_empty_str(obj, &["hook_event_name", "hookEventName", "event"])
            .unwrap_or_default();
        let session_id = first_non_empty_str(obj, &["session_id", "sessionId"]);
        let transcript_path =
            first_non_empty_str(obj, &["transcript_path", "transcriptPath"]).map(|p| expand_tilde(&p));
        let cwd = first_non_empty_str(obj, &["cwd", "working_directory"]);
        let source = first_non_empty_str(obj, &["source"]);
        let explicit_pid = parse_i32(obj.get("pid"))
            .or_else(|| parse_i32(obj.get("process_id")))
            .or(caller_pid);
        let tool_name = first_non_empty_str(obj, &["tool_name", "toolName"]);
        let notification_type =
            first_non_empty_str(obj, &["notification_type", "notificationType"]);
        let message = first_non_empty_str(obj, &["message", "title"]);

        if event_name.is_empty() && session_id.is_none() {
            return (None, None);
        }

        let lower_event = event_name.to_lowercase();
        let binding = if lower_event == "sessionend" || lower_event == "session_end" {
            self.remove_binding("claude", session_id.as_deref(), explicit_pid, cwd.as_deref());
            None
        } else if let Some(sid) = session_id {
            let new_binding = HookSessionBinding {
                provider_id: "claude".to_string(),
                session_id: sid,
                transcript_path,
                cwd: cwd.clone(),
                pid: explicit_pid,
                source: source.clone(),
                last_event_name: if event_name.is_empty() {
                    "unknown".to_string()
                } else {
                    event_name
                },
                updated_at: now,
            };
            let force_replace = lower_event == "sessionstart" || lower_event == "session_start";
            self.record(new_binding.clone(), force_replace);
            Some(new_binding)
        } else {
            None
        };

        let hook_event = make_claude_hook_event(
            &lower_event,
            source.as_deref(),
            tool_name.as_deref(),
            notification_type.as_deref(),
            message.as_deref(),
            explicit_pid,
            cwd,
        );
        (binding, hook_event)
    }

    pub fn ingest_agy_hook(
        &self,
        data: &[u8],
        caller_pid: Option<i32>,
        now: DateTime<Utc>,
    ) -> (Option<HookSessionBinding>, Option<HookEvent>) {
        let Ok(val) = serde_json::from_slice::<Value>(data) else {
            return (None, None);
        };
        let Some(obj) = val.as_object() else {
            return (None, None);
        };

        let event_name =
            first_non_empty_str(obj, &["hook_event_name", "hookEventName", "event", "type"])
                .unwrap_or_default();
        let session_id = first_non_empty_str(
            obj,
            &["conversation_id", "conversationId", "session_id", "sessionId"],
        );
        let transcript_path =
            first_non_empty_str(obj, &["transcript_path", "transcriptPath"]).map(|p| expand_tilde(&p));
        let cwd = first_non_empty_str(obj, &["cwd", "workspace", "working_directory"]);
        let source = first_non_empty_str(obj, &["source"]);
        let explicit_pid = parse_i32(obj.get("pid")).or(caller_pid);
        let tool_name = first_non_empty_str(obj, &["tool_name", "toolName", "tool"]);
        let message = first_non_empty_str(obj, &["message", "detail"]);

        if event_name.is_empty() && session_id.is_none() {
            return (None, None);
        }

        let lower_event = event_name.to_lowercase();
        let binding = if lower_event == "sessionend" || lower_event == "session_end" {
            self.remove_binding("agy", session_id.as_deref(), explicit_pid, cwd.as_deref());
            None
        } else if let Some(sid) = session_id {
            let new_binding = HookSessionBinding {
                provider_id: "agy".to_string(),
                session_id: sid,
                transcript_path,
                cwd: cwd.clone(),
                pid: explicit_pid,
                source,
                last_event_name: if event_name.is_empty() {
                    "unknown".to_string()
                } else {
                    event_name
                },
                updated_at: now,
            };
            let force_replace = lower_event == "sessionstart" || lower_event == "session_start";
            self.record(new_binding.clone(), force_replace);
            Some(new_binding)
        } else {
            None
        };

        let hook_event = make_agy_hook_event(
            &lower_event,
            tool_name.as_deref(),
            message.as_deref(),
            explicit_pid,
            cwd,
        );
        (binding, hook_event)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn resolve_binding(
        &self,
        provider_id: &str,
        pid: Option<i32>,
        explicit_session_id: Option<&str>,
        cwd: Option<&str>,
        allow_cwd_fallback: bool,
        now: DateTime<Utc>,
        max_age_secs: i64,
    ) -> Option<HookSessionBinding> {
        let lower_provider = provider_id.to_lowercase();
        let resolved_cwd_key = if allow_cwd_fallback {
            cwd.filter(|s| !s.is_empty())
                .map(|c| cwd_key(&lower_provider, c))
        } else {
            None
        };

        let m = self.maps.lock().unwrap();
        let is_fresh = |b: &HookSessionBinding| -> bool {
            b.provider_id == lower_provider
                && (now - b.updated_at) <= Duration::seconds(max_age_secs)
        };

        if let Some(sid) = explicit_session_id.map(str::trim).filter(|s| !s.is_empty()) {
            if let Some(matched) = m.by_session_id.get(sid) {
                if is_fresh(matched) {
                    return Some(matched.clone());
                }
            }
        }

        if let Some(p) = pid {
            if let Some(matched) = m.by_pid.get(&p) {
                if is_fresh(matched) {
                    return Some(matched.clone());
                }
            }
        }

        if let Some(key) = resolved_cwd_key {
            if let Some(matched) = m.latest_by_provider_and_cwd.get(&key) {
                if is_fresh(matched) {
                    return Some(matched.clone());
                }
            }
        }

        None
    }

    #[allow(clippy::too_many_arguments)]
    pub fn resolve_transcript_path(
        &self,
        provider_id: &str,
        pid: Option<i32>,
        explicit_session_id: Option<&str>,
        cwd: Option<&str>,
        allow_cwd_fallback: bool,
        now: DateTime<Utc>,
        max_age_secs: i64,
    ) -> Option<PathBuf> {
        let binding = self.resolve_binding(
            provider_id,
            pid,
            explicit_session_id,
            cwd,
            allow_cwd_fallback,
            now,
            max_age_secs,
        )?;
        let path = binding.transcript_path.filter(|p| !p.is_empty())?;
        let pb = PathBuf::from(&path);
        pb.exists().then_some(pb)
    }

    pub fn all_bindings(&self) -> Vec<HookSessionBinding> {
        let mut vals: Vec<HookSessionBinding> = self
            .maps
            .lock()
            .unwrap()
            .by_session_id
            .values()
            .cloned()
            .collect();
        vals.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        vals
    }

    fn record(&self, binding: HookSessionBinding, force_replace_for_pid_and_cwd: bool) {
        // Resolve symlinks outside the mutex so filesystem I/O never stalls concurrent readers.
        let precomputed_cwd_key = binding
            .cwd
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(|c| cwd_key(&binding.provider_id, c));

        let fallback_existing_cwd = if binding.cwd.is_none() {
            self.maps
                .lock()
                .unwrap()
                .by_session_id
                .get(&binding.session_id)
                .and_then(|b| b.cwd.clone())
        } else {
            None
        };

        let effective_cwd_key = precomputed_cwd_key.or_else(|| {
            fallback_existing_cwd
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(|c| cwd_key(&binding.provider_id, c))
        });

        let mut m = self.maps.lock().unwrap();
        prune_expired_locked(&mut m, binding.updated_at, DEFAULT_MAX_AGE_SECS);

        let existing = m.by_session_id.get(&binding.session_id).cloned();
        let merged = HookSessionBinding {
            provider_id: binding.provider_id,
            session_id: binding.session_id,
            transcript_path: binding
                .transcript_path
                .or_else(|| existing.as_ref().and_then(|e| e.transcript_path.clone())),
            cwd: binding
                .cwd
                .or_else(|| existing.as_ref().and_then(|e| e.cwd.clone())),
            pid: binding.pid.or_else(|| existing.as_ref().and_then(|e| e.pid)),
            source: binding
                .source
                .or_else(|| existing.as_ref().and_then(|e| e.source.clone())),
            last_event_name: binding.last_event_name,
            updated_at: binding.updated_at,
        };
        m.by_session_id
            .insert(merged.session_id.clone(), merged.clone());

        if let Some(pid) = merged.pid {
            let should_write = force_replace_for_pid_and_cwd
                || m.by_pid
                    .get(&pid)
                    .map(|cur| cur.session_id == merged.session_id)
                    .unwrap_or(true);
            if should_write {
                m.by_pid.insert(pid, merged.clone());
            }
        }
        if let Some(key) = effective_cwd_key {
            let should_write = force_replace_for_pid_and_cwd
                || m.latest_by_provider_and_cwd
                    .get(&key)
                    .map(|cur| cur.session_id == merged.session_id)
                    .unwrap_or(true);
            if should_write {
                m.latest_by_provider_and_cwd.insert(key, merged);
            }
        }
    }

    fn remove_binding(
        &self,
        provider_id: &str,
        session_id: Option<&str>,
        pid: Option<i32>,
        cwd: Option<&str>,
    ) {
        let lower_provider = provider_id.to_lowercase();
        let explicit_cwd_key = cwd
            .filter(|s| !s.is_empty())
            .map(|c| cwd_key(&lower_provider, c));
        let existing_cwd = session_id.and_then(|sid| {
            self.maps
                .lock()
                .unwrap()
                .by_session_id
                .get(sid)
                .and_then(|b| b.cwd.clone())
        });
        let existing_cwd_key = existing_cwd
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(|c| cwd_key(&lower_provider, c));

        let mut m = self.maps.lock().unwrap();
        if let Some(sid) = session_id {
            if let Some(existing) = m.by_session_id.remove(sid) {
                if let Some(ep) = existing.pid {
                    if m.by_pid.get(&ep).map(|b| b.session_id.as_str()) == Some(sid) {
                        m.by_pid.remove(&ep);
                    }
                }
                if let Some(ref key) = existing_cwd_key {
                    if m.latest_by_provider_and_cwd
                        .get(key)
                        .map(|b| b.session_id.as_str())
                        == Some(sid)
                    {
                        m.latest_by_provider_and_cwd.remove(key);
                    }
                }
            }
        }
        if let Some(p) = pid {
            let matches = m
                .by_pid
                .get(&p)
                .map(|cur| session_id.is_none() || Some(cur.session_id.as_str()) == session_id)
                .unwrap_or(false);
            if matches {
                m.by_pid.remove(&p);
            }
        }
        if let Some(ref key) = explicit_cwd_key {
            let matches = m
                .latest_by_provider_and_cwd
                .get(key)
                .map(|cur| session_id.is_none() || Some(cur.session_id.as_str()) == session_id)
                .unwrap_or(false);
            if matches {
                m.latest_by_provider_and_cwd.remove(key);
            }
        }
    }
}

fn prune_expired_locked(m: &mut RegistryMaps, reference: DateTime<Utc>, max_age_secs: i64) {
    let cutoff = reference - Duration::seconds(max_age_secs);
    m.by_session_id.retain(|_, v| v.updated_at >= cutoff);
    m.by_pid.retain(|_, v| v.updated_at >= cutoff);
    m.latest_by_provider_and_cwd
        .retain(|_, v| v.updated_at >= cutoff);
}

fn cwd_key(provider_id: &str, cwd: &str) -> String {
    let resolved = std::fs::canonicalize(cwd)
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| cwd.to_string());
    let trimmed = if resolved.len() > 1 {
        resolved.trim_end_matches(['/', '\\'])
    } else {
        resolved.as_str()
    };
    format!("{}|{}", provider_id.to_lowercase(), trimmed)
}

fn make_claude_hook_event(
    lower_event: &str,
    source: Option<&str>,
    tool_name: Option<&str>,
    notification_type: Option<&str>,
    message: Option<&str>,
    pid: Option<i32>,
    cwd: Option<String>,
) -> Option<HookEvent> {
    let mk = |state: AgentState, detail: String, ttl: f64| HookEvent {
        pid,
        provider_id: Some("claude".to_string()),
        cwd: cwd.clone(),
        state,
        detail: Some(detail),
        ttl_seconds: Some(ttl),
    };

    match lower_event {
        "sessionstart" | "session_start" => {
            let detail = source
                .map(|s| format!("會話就緒（{s}）"))
                .unwrap_or_else(|| "會話就緒".to_string());
            Some(mk(AgentState::Idle, detail, 15.0))
        }
        "userpromptsubmit" | "user_prompt_submit" => {
            Some(mk(AgentState::Working, "思考回覆中".to_string(), 45.0))
        }
        "pretooluse" | "pre_tool_use" => {
            let tool = tool_name.unwrap_or("工具");
            Some(mk(AgentState::Working, format!("呼叫 {tool}"), 45.0))
        }
        "posttooluse" | "post_tool_use" => {
            let tool = tool_name.unwrap_or("工具");
            Some(mk(
                AgentState::Working,
                format!("處理 {tool} 結果中"),
                30.0,
            ))
        }
        "permissionrequest" | "permission_request" => {
            let detail = tool_name
                .map(|t| format!("等待確認指令（{t}）"))
                .or_else(|| message.map(|m| m.to_string()))
                .unwrap_or_else(|| "等待確認指令".to_string());
            Some(mk(AgentState::Waiting, detail, 180.0))
        }
        "notification" => {
            let notif_lower = notification_type.unwrap_or("").to_lowercase();
            let msg_lower = message.unwrap_or("").to_lowercase();
            if notif_lower.contains("permission")
                || notif_lower.contains("approval")
                || msg_lower.contains("permission")
                || msg_lower.contains("approve")
            {
                return Some(mk(
                    AgentState::Waiting,
                    message.unwrap_or("等待確認指令").to_string(),
                    180.0,
                ));
            }
            if notif_lower.contains("elicitation")
                || notif_lower.contains("question")
                || notif_lower.contains("input")
                || msg_lower.contains("question")
            {
                return Some(mk(
                    AgentState::Waiting,
                    message.unwrap_or("等待使用者回答").to_string(),
                    180.0,
                ));
            }
            if notif_lower.contains("idle") {
                return Some(mk(
                    AgentState::Idle,
                    message.unwrap_or("回合完成，等待輸入").to_string(),
                    30.0,
                ));
            }
            None
        }
        "stop" | "stopfailure" | "stop_failure" | "interrupt" => {
            let detail = if lower_event.contains("interrupt") {
                "已中斷"
            } else {
                "回合完成，等待輸入"
            };
            Some(mk(AgentState::Idle, detail.to_string(), 20.0))
        }
        "sessionend" | "session_end" => {
            Some(mk(AgentState::Idle, "會話已結束".to_string(), 10.0))
        }
        _ => None,
    }
}

fn make_agy_hook_event(
    lower_event: &str,
    tool_name: Option<&str>,
    message: Option<&str>,
    pid: Option<i32>,
    cwd: Option<String>,
) -> Option<HookEvent> {
    let mk = |state: AgentState, detail: String, ttl: f64| HookEvent {
        pid,
        provider_id: Some("agy".to_string()),
        cwd: cwd.clone(),
        state,
        detail: Some(detail),
        ttl_seconds: Some(ttl),
    };

    match lower_event {
        "sessionstart" | "session_start" => {
            Some(mk(AgentState::Idle, "會話就緒".to_string(), 15.0))
        }
        "beforetool" | "before_tool" | "pretooluse" | "pre_tool_use" => {
            let tool = tool_name.unwrap_or("工具");
            Some(mk(AgentState::Working, format!("呼叫 {tool}"), 45.0))
        }
        "aftertool" | "after_tool" | "posttooluse" | "post_tool_use" => {
            let tool = tool_name.unwrap_or("工具");
            Some(mk(
                AgentState::Working,
                format!("處理 {tool} 結果中"),
                30.0,
            ))
        }
        "notification" | "permissionrequest" | "permission_request" | "approval" => Some(mk(
            AgentState::Waiting,
            message.unwrap_or("等待確認指令").to_string(),
            180.0,
        )),
        "stop" | "afteragent" | "after_agent" | "turn_complete" | "sessionend" | "session_end" => {
            Some(mk(
                AgentState::Idle,
                message.unwrap_or("回合完成，等待輸入").to_string(),
                20.0,
            ))
        }
        _ => None,
    }
}

fn first_non_empty_str(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Option<String> {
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

fn parse_i32(raw: Option<&Value>) -> Option<i32> {
    let v = raw?;
    if let Some(n) = v.as_i64() {
        return (n > 0 && n <= i32::MAX as i64).then_some(n as i32);
    }
    if let Some(s) = v.as_str() {
        if let Ok(n) = s.trim().parse::<i32>() {
            return (n > 0).then_some(n);
        }
    }
    None
}
