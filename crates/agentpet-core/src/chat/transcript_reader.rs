use crate::detection::ClaudeAgentProvider;
use crate::models::{AgentInstance, ChatMessage, ChatRole, ChatSessionHistory};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

const MAX_TAIL_BYTES: u64 = 2 * 1024 * 1024;

/// Read-only transcript parser for Claude Code, OpenAI Codex CLI, and Antigravity CLI.
pub struct ChatTranscriptReader;

impl ChatTranscriptReader {
    pub fn load_history(
        agent: &AgentInstance,
        max_messages: usize,
        override_session_id: Option<&str>,
    ) -> ChatSessionHistory {
        let launch_model = Self::extract_model_from_launch_args(&agent.launch_args);
        let effective_args = match override_session_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(sid) => format!("--resume {sid}"),
            None => agent.launch_args.clone(),
        };

        let log_path = match agent.provider_id.to_lowercase().as_str() {
            "claude" => ClaudeAgentProvider::default().locate_latest_project_log(
                agent.cwd.as_deref(),
                agent.started_at,
                &effective_args,
            ),
            _ => None,
        };

        let Some(path) = log_path else {
            return ChatSessionHistory {
                session_id: override_session_id.map(|s| s.to_string()),
                transcript_path: None,
                messages: Vec::new(),
                current_model: launch_model,
            };
        };

        let Some(lines) = read_tail_lines(&path, MAX_TAIL_BYTES) else {
            return ChatSessionHistory {
                session_id: override_session_id.map(|s| s.to_string()),
                transcript_path: None,
                messages: Vec::new(),
                current_model: launch_model,
            };
        };

        let fallback_sid = path
            .file_stem()
            .and_then(|s| s.to_str())
            .map(|s| s.to_string());

        let (session_id, messages, model) = match agent.provider_id.to_lowercase().as_str() {
            "claude" => Self::parse_claude_transcript(&lines, fallback_sid.as_deref(), max_messages),
            "codex" => Self::parse_codex_transcript(&lines, fallback_sid.as_deref(), max_messages),
            "agy" => Self::parse_agy_transcript(&lines, fallback_sid.as_deref(), max_messages),
            _ => (None, Vec::new(), None),
        };

        ChatSessionHistory {
            session_id,
            transcript_path: Some(path.to_string_lossy().into_owned()),
            messages,
            current_model: model.or(launch_model),
        }
    }

    pub fn parse_claude_transcript(
        lines: &[String],
        fallback_session_id: Option<&str>,
        max_messages: usize,
    ) -> (Option<String>, Vec<ChatMessage>, Option<String>) {
        let mut session_id = fallback_session_id.map(|s| s.to_string());
        let mut detected_model: Option<String> = None;
        let mut messages: Vec<ChatMessage> = Vec::new();

        for (index, line) in lines.iter().enumerate() {
            let Ok(val) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            let Some(obj) = val.as_object() else {
                continue;
            };

            if let Some(sid) = obj
                .get("sessionId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                session_id = Some(sid.to_string());
            }

            let kind = obj
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_lowercase();
            if matches!(
                kind.as_str(),
                "file-history-snapshot" | "summary" | "queue-operation" | "progress"
            ) {
                continue;
            }

            if kind == "user" {
                if let Some(raw_user) = obj
                    .get("message")
                    .and_then(Value::as_object)
                    .and_then(|m| m.get("content"))
                    .and_then(Value::as_str)
                {
                    if raw_user.contains("<command-name>/clear</command-name>") {
                        messages.clear();
                        continue;
                    }
                }
            }

            if obj.get("isMeta").and_then(Value::as_bool) == Some(true) {
                continue;
            }

            let timestamp = obj
                .get("timestamp")
                .and_then(Value::as_str)
                .and_then(parse_iso_timestamp);
            let entry_id = obj
                .get("uuid")
                .and_then(Value::as_str)
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("claude-{index}"));

            if kind == "user" {
                let raw_text = obj
                    .get("message")
                    .and_then(Value::as_object)
                    .map(extract_claude_user_text)
                    .or_else(|| {
                        obj.get("content")
                            .and_then(Value::as_str)
                            .map(|s| s.to_string())
                    })
                    .unwrap_or_default();
                let trimmed = raw_text.trim();
                if !trimmed.is_empty() && !is_noisy_claude_local_text(trimmed) {
                    messages.push(ChatMessage::with_id(
                        format!("{entry_id}-{index}-u"),
                        ChatRole::User,
                        trimmed,
                        None,
                        timestamp,
                    ));
                }
            } else if kind == "assistant" {
                let Some(message) = obj.get("message").and_then(Value::as_object) else {
                    continue;
                };
                if let Some(model) = message
                    .get("model")
                    .and_then(Value::as_str)
                    .filter(|m| !m.is_empty() && !m.starts_with('<'))
                {
                    detected_model = Some(model.to_string());
                }
                let msg_id = message
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or(&entry_id);

                if let Some(content_str) = message.get("content").and_then(Value::as_str) {
                    append_dedup(
                        &mut messages,
                        format!("{msg_id}-{index}-t"),
                        ChatRole::Assistant,
                        content_str,
                        timestamp,
                    );
                } else if let Some(blocks) = message.get("content").and_then(Value::as_array) {
                    for (b_idx, block) in blocks.iter().enumerate() {
                        let Some(b) = block.as_object() else {
                            continue;
                        };
                        let btype = b
                            .get("type")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_lowercase();
                        if btype == "text" {
                            if let Some(text) = b.get("text").and_then(Value::as_str) {
                                append_dedup(
                                    &mut messages,
                                    format!("{msg_id}-{index}-t-{b_idx}"),
                                    ChatRole::Assistant,
                                    text,
                                    timestamp,
                                );
                            }
                        } else if btype == "tool_use" {
                            let name = b
                                .get("name")
                                .and_then(Value::as_str)
                                .unwrap_or("Tool")
                                .to_string();
                            let tool_id = b
                                .get("id")
                                .and_then(Value::as_str)
                                .map(|s| s.to_string())
                                .unwrap_or_else(|| format!("{msg_id}-tool-{b_idx}"));
                            let summary = summarize_tool_use(&name, b.get("input"));
                            messages.push(ChatMessage::with_id(
                                format!("{tool_id}-{index}"),
                                ChatRole::Tool,
                                summary,
                                Some(name),
                                timestamp,
                            ));
                        }
                    }
                }
            }
        }

        let sliced = tail_slice(messages, max_messages);
        (session_id, sliced, detected_model)
    }

    pub fn parse_codex_transcript(
        lines: &[String],
        fallback_session_id: Option<&str>,
        max_messages: usize,
    ) -> (Option<String>, Vec<ChatMessage>, Option<String>) {
        let mut session_id = fallback_session_id.map(|s| s.to_string());
        let mut detected_model: Option<String> = None;
        let mut messages: Vec<ChatMessage> = Vec::new();

        for (index, line) in lines.iter().enumerate() {
            let Ok(val) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            let Some(obj) = val.as_object() else {
                continue;
            };
            let kind = obj
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_lowercase();
            let payload = obj.get("payload").and_then(Value::as_object);
            let payload_type = payload
                .and_then(|p| p.get("type").and_then(Value::as_str))
                .unwrap_or("")
                .to_lowercase();
            let timestamp = obj
                .get("timestamp")
                .and_then(Value::as_str)
                .and_then(parse_iso_timestamp);

            if kind == "session_meta" || kind == "turn_context" {
                if kind == "session_meta" {
                    if let Some(sid) = payload
                        .and_then(|p| p.get("id").and_then(Value::as_str))
                        .filter(|s| !s.is_empty())
                    {
                        session_id = Some(sid.to_string());
                    }
                }
                if let Some(model) = payload
                    .and_then(|p| p.get("model").and_then(Value::as_str))
                    .filter(|s| !s.is_empty())
                {
                    detected_model = Some(model.to_string());
                }
                continue;
            }

            if kind == "event_msg" {
                if let Some(p) = payload {
                    if payload_type == "user_message" {
                        if let Some(raw) = p.get("message").and_then(Value::as_str) {
                            append_dedup(
                                &mut messages,
                                format!("codex-{index}-eu"),
                                ChatRole::User,
                                raw,
                                timestamp,
                            );
                        }
                    } else if payload_type == "agent_message" {
                        if let Some(raw) = p.get("message").and_then(Value::as_str) {
                            append_dedup(
                                &mut messages,
                                format!("codex-{index}-ea"),
                                ChatRole::Assistant,
                                raw,
                                timestamp,
                            );
                        }
                    }
                }
                continue;
            }

            if kind == "response_item" {
                if let Some(p) = payload {
                    if payload_type == "message" {
                        let role = p
                            .get("role")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_lowercase();
                        let text = extract_codex_content(p.get("content"));
                        if role == "user" {
                            append_dedup(
                                &mut messages,
                                format!("codex-{index}-ru"),
                                ChatRole::User,
                                &text,
                                timestamp,
                            );
                        } else if role == "assistant" {
                            append_dedup(
                                &mut messages,
                                format!("codex-{index}-ra"),
                                ChatRole::Assistant,
                                &text,
                                timestamp,
                            );
                        }
                    } else if matches!(
                        payload_type.as_str(),
                        "function_call" | "custom_tool_call" | "local_shell_call"
                    ) {
                        let name = p
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or(if payload_type == "local_shell_call" {
                                "shell"
                            } else {
                                "Tool"
                            })
                            .to_string();
                        let call_id = p
                            .get("call_id")
                            .and_then(Value::as_str)
                            .unwrap_or("codex-tool");
                        let summary = summarize_codex_tool(&name, p);
                        messages.push(ChatMessage::with_id(
                            format!("{call_id}-{index}"),
                            ChatRole::Tool,
                            summary,
                            Some(name),
                            timestamp,
                        ));
                    }
                }
            }
        }

        let sliced = tail_slice(messages, max_messages);
        (session_id, sliced, detected_model)
    }

    pub fn parse_agy_transcript(
        lines: &[String],
        fallback_session_id: Option<&str>,
        max_messages: usize,
    ) -> (Option<String>, Vec<ChatMessage>, Option<String>) {
        let mut session_id = fallback_session_id.map(|s| s.to_string());
        let mut detected_model: Option<String> = None;
        let mut messages: Vec<ChatMessage> = Vec::new();

        for (index, line) in lines.iter().enumerate() {
            let Ok(val) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            let Some(obj) = val.as_object() else {
                continue;
            };
            if let Some(sid) = obj
                .get("conversation_id")
                .or_else(|| obj.get("session_id"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                session_id = Some(sid.to_string());
            }
            if let Some(model) = obj
                .get("model")
                .or_else(|| obj.get("modelVersion"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                detected_model = Some(model.to_string());
            }

            let role = obj
                .get("role")
                .or_else(|| obj.get("author"))
                .or_else(|| obj.get("type"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_lowercase();
            let text = extract_generic_text(obj);
            let entry_id = obj
                .get("id")
                .and_then(Value::as_str)
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("agy-{index}"));

            if role == "user" && !text.is_empty() {
                messages.push(ChatMessage::with_id(
                    format!("{entry_id}-{index}-u"),
                    ChatRole::User,
                    text,
                    None,
                    None,
                ));
            } else if matches!(role.as_str(), "model" | "assistant" | "response")
                && !text.is_empty()
            {
                messages.push(ChatMessage::with_id(
                    format!("{entry_id}-{index}-a"),
                    ChatRole::Assistant,
                    text,
                    None,
                    None,
                ));
            }
        }

        let sliced = tail_slice(messages, max_messages);
        (session_id, sliced, detected_model)
    }

    pub fn extract_model_from_launch_args(args: &str) -> Option<String> {
        let tokens: Vec<&str> = args.split_whitespace().collect();
        for (idx, tok) in tokens.iter().enumerate() {
            if let Some(val) = tok
                .strip_prefix("--model=")
                .or_else(|| tok.strip_prefix("-m="))
            {
                let clean = val.trim_matches(['"', '\'']);
                if !clean.is_empty() {
                    return Some(clean.to_string());
                }
            }
            if *tok == "--model" || *tok == "-m" {
                if let Some(next) = tokens.get(idx + 1) {
                    let clean = next.trim_matches(['"', '\'']);
                    if !clean.is_empty() && !clean.starts_with('-') {
                        return Some(clean.to_string());
                    }
                }
            }
        }
        None
    }
}

pub fn read_tail_lines(path: &Path, max_bytes: u64) -> Option<Vec<String>> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let start = len.saturating_sub(max_bytes);
    if start > 0 {
        file.seek(SeekFrom::Start(start)).ok()?;
    }
    let mut buf = Vec::new();
    file.read_to_end(&mut buf).ok()?;
    let text = String::from_utf8_lossy(&buf);
    let mut lines: Vec<String> = text.lines().map(|l| l.to_string()).collect();
    if start > 0 && !lines.is_empty() {
        lines.remove(0);
    }
    Some(lines)
}

fn parse_iso_timestamp(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

fn append_dedup(
    messages: &mut Vec<ChatMessage>,
    id: String,
    role: ChatRole,
    text: &str,
    timestamp: Option<DateTime<Utc>>,
) {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return;
    }
    if let Some(last) = messages.last() {
        if last.role == role && last.text == trimmed {
            return;
        }
    }
    messages.push(ChatMessage::with_id(id, role, trimmed, None, timestamp));
}

fn tail_slice(mut messages: Vec<ChatMessage>, max_messages: usize) -> Vec<ChatMessage> {
    if max_messages == 0 {
        return Vec::new();
    }
    if messages.len() > max_messages {
        let drop_n = messages.len() - max_messages;
        messages.drain(..drop_n);
    }
    messages
}

fn extract_claude_user_text(message: &serde_json::Map<String, Value>) -> String {
    if let Some(s) = message.get("content").and_then(Value::as_str) {
        return s.to_string();
    }
    if let Some(arr) = message.get("content").and_then(Value::as_array) {
        let mut parts = Vec::new();
        for item in arr {
            if let Some(obj) = item.as_object() {
                if obj.get("type").and_then(Value::as_str) == Some("text") {
                    if let Some(t) = obj.get("text").and_then(Value::as_str) {
                        parts.push(t.to_string());
                    }
                }
            }
        }
        return parts.join("\n");
    }
    String::new()
}

fn is_noisy_claude_local_text(text: &str) -> bool {
    text.starts_with("<local-command-stdout>")
        || text.starts_with("<local-command-caveat>")
        || text.starts_with("<command-name>")
}

fn summarize_tool_use(name: &str, input: Option<&Value>) -> String {
    let Some(obj) = input.and_then(Value::as_object) else {
        return name.to_string();
    };
    if let Some(cmd) = obj
        .get("command")
        .or_else(|| obj.get("cmd"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        return format!("{name}: {cmd}");
    }
    if let Some(path) = obj
        .get("file_path")
        .or_else(|| obj.get("path"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        let base = Path::new(path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(path);
        return format!("{name}: {base}");
    }
    name.to_string()
}

fn extract_codex_content(val: Option<&Value>) -> String {
    let Some(v) = val else {
        return String::new();
    };
    if let Some(s) = v.as_str() {
        return s.to_string();
    }
    if let Some(arr) = v.as_array() {
        let mut out = Vec::new();
        for item in arr {
            if let Some(t) = item
                .as_object()
                .and_then(|o| o.get("text").and_then(Value::as_str))
            {
                out.push(t.to_string());
            }
        }
        return out.join("\n");
    }
    String::new()
}

fn summarize_codex_tool(name: &str, payload: &serde_json::Map<String, Value>) -> String {
    if let Some(raw_args) = payload.get("arguments").and_then(Value::as_str) {
        if let Ok(parsed) = serde_json::from_str::<Value>(raw_args) {
            if let Some(cmd) = parsed
                .get("command")
                .or_else(|| parsed.get("cmd"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                return format!("{name}: {cmd}");
            }
        }
    }
    name.to_string()
}

fn extract_generic_text(obj: &serde_json::Map<String, Value>) -> String {
    for key in ["text", "content", "message"] {
        if let Some(s) = obj.get(key).and_then(Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    String::new()
}
