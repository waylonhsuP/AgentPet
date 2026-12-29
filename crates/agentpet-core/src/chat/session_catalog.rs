use crate::chat::transcript_reader::{read_tail_lines, ChatTranscriptReader};
use crate::detection::ClaudeAgentProvider;
use crate::models::{user_home_dir, ChatRole, ResumableSessionSummary};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::HashSet;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct SessionCatalogRoots {
    pub claude_projects_root: PathBuf,
    pub codex_sessions_root: PathBuf,
    pub agy_brain_root: PathBuf,
}

impl Default for SessionCatalogRoots {
    fn default() -> Self {
        let home = user_home_dir();
        Self {
            claude_projects_root: home.join(".claude").join("projects"),
            codex_sessions_root: home.join(".codex").join("sessions"),
            agy_brain_root: home
                .join(".gemini")
                .join("antigravity-cli")
                .join("brain"),
        }
    }
}

/// Read-only discovery catalog for resumable historical sessions across Claude, Codex, and Agy.
pub struct SessionHistoryCatalog;

impl SessionHistoryCatalog {
    pub fn list_sessions(
        provider_id: &str,
        cwd: &str,
        limit: usize,
        current_session_id: Option<&str>,
        active_session_ids: &HashSet<String>,
        roots: &SessionCatalogRoots,
    ) -> Vec<ResumableSessionSummary> {
        let trimmed_cwd = cwd.trim();
        if trimmed_cwd.is_empty() || limit == 0 {
            return Vec::new();
        }
        let current = current_session_id.map(str::trim).filter(|s| !s.is_empty());

        match provider_id.to_lowercase().as_str() {
            "claude" => list_claude_sessions(
                trimmed_cwd,
                limit,
                current,
                active_session_ids,
                &roots.claude_projects_root,
            ),
            "codex" => list_codex_sessions(
                trimmed_cwd,
                limit,
                current,
                active_session_ids,
                &roots.codex_sessions_root,
            ),
            "agy" => list_agy_sessions(
                trimmed_cwd,
                limit,
                current,
                active_session_ids,
                &roots.agy_brain_root,
            ),
            _ => Vec::new(),
        }
    }
}

fn list_claude_sessions(
    cwd: &str,
    limit: usize,
    current_session_id: Option<&str>,
    active_session_ids: &HashSet<String>,
    projects_root: &Path,
) -> Vec<ResumableSessionSummary> {
    let encoded = ClaudeAgentProvider::encode_project_path(cwd);
    let project_dir = projects_root.join(encoded);
    if !project_dir.is_dir() {
        return Vec::new();
    }

    let mut files: Vec<(PathBuf, DateTime<Utc>)> = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&project_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) != Some("jsonl") {
                continue;
            }
            let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("");
            if stem.starts_with("agent-") {
                continue;
            }
            if let Ok(mtime) = entry.metadata().and_then(|m| m.modified()) {
                files.push((path, mtime.into()));
            }
        }
    }

    files.sort_by(|a, b| b.1.cmp(&a.1));

    let mut out = Vec::new();
    for (path, mtime) in files {
        if out.len() >= limit {
            break;
        }
        let Some(lines) = read_tail_lines(&path, 512 * 1024) else {
            continue;
        };
        let fallback_sid = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string();
        let (sid_opt, messages, _) =
            ChatTranscriptReader::parse_claude_transcript(&lines, Some(&fallback_sid), 40);
        let sid = sid_opt.unwrap_or(fallback_sid);
        if sid.is_empty() || messages.is_empty() {
            continue;
        }
        let title = messages
            .iter()
            .find(|m| m.role == ChatRole::User)
            .or_else(|| messages.first())
            .map(|m| truncate_preview(&m.text, 72))
            .unwrap_or_else(|| sid.clone());
        let last_preview = messages
            .iter()
            .rev()
            .find(|m| m.role == ChatRole::Assistant)
            .map(|m| truncate_preview(&m.text, 96));

        out.push(ResumableSessionSummary {
            is_current_session: current_session_id == Some(sid.as_str()),
            is_active_in_other_agent: active_session_ids.contains(&sid)
                && current_session_id != Some(sid.as_str()),
            id: sid,
            provider_id: "claude".to_string(),
            cwd: cwd.to_string(),
            title,
            last_message_preview: last_preview,
            updated_at: mtime,
            transcript_path: path.to_string_lossy().into_owned(),
        });
    }
    out
}

fn list_codex_sessions(
    cwd: &str,
    limit: usize,
    current_session_id: Option<&str>,
    active_session_ids: &HashSet<String>,
    sessions_root: &Path,
) -> Vec<ResumableSessionSummary> {
    if !sessions_root.is_dir() {
        return Vec::new();
    }
    let normalized_target = normalize_dir(cwd);
    let mut files = Vec::new();
    collect_jsonl_recursive(sessions_root, 4, &mut files);
    files.sort_by(|a, b| b.1.cmp(&a.1));

    let mut out = Vec::new();
    for (path, mtime) in files {
        if out.len() >= limit {
            break;
        }
        let Some(lines) = read_tail_lines(&path, 512 * 1024) else {
            continue;
        };
        let mut session_cwd: Option<String> = None;
        for line in lines.iter().take(20) {
            if let Ok(val) = serde_json::from_str::<Value>(line) {
                if let Some(c) = val
                    .get("payload")
                    .and_then(Value::as_object)
                    .and_then(|p| p.get("cwd"))
                    .and_then(Value::as_str)
                {
                    session_cwd = Some(c.to_string());
                    break;
                }
            }
        }
        if let Some(ref scwd) = session_cwd {
            if normalize_dir(scwd) != normalized_target {
                continue;
            }
        } else {
            continue;
        }

        let (sid_opt, messages, _) =
            ChatTranscriptReader::parse_codex_transcript(&lines, None, 40);
        let sid = sid_opt.unwrap_or_else(|| {
            path.file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string()
        });
        if sid.is_empty() || messages.is_empty() {
            continue;
        }
        let title = messages
            .iter()
            .find(|m| m.role == ChatRole::User)
            .or_else(|| messages.first())
            .map(|m| truncate_preview(&m.text, 72))
            .unwrap_or_else(|| sid.clone());
        let last_preview = messages
            .iter()
            .rev()
            .find(|m| m.role == ChatRole::Assistant)
            .map(|m| truncate_preview(&m.text, 96));

        out.push(ResumableSessionSummary {
            is_current_session: current_session_id == Some(sid.as_str()),
            is_active_in_other_agent: active_session_ids.contains(&sid)
                && current_session_id != Some(sid.as_str()),
            id: sid,
            provider_id: "codex".to_string(),
            cwd: cwd.to_string(),
            title,
            last_message_preview: last_preview,
            updated_at: mtime,
            transcript_path: path.to_string_lossy().into_owned(),
        });
    }
    out
}

fn list_agy_sessions(
    cwd: &str,
    limit: usize,
    current_session_id: Option<&str>,
    active_session_ids: &HashSet<String>,
    brain_root: &Path,
) -> Vec<ResumableSessionSummary> {
    if !brain_root.is_dir() {
        return Vec::new();
    }
    let normalized_target = normalize_dir(cwd);
    let mut files = Vec::new();
    collect_jsonl_recursive(brain_root, 3, &mut files);
    files.sort_by(|a, b| b.1.cmp(&a.1));

    let mut out = Vec::new();
    for (path, mtime) in files {
        if out.len() >= limit {
            break;
        }
        let Some(lines) = read_tail_lines(&path, 512 * 1024) else {
            continue;
        };
        let mut matched_cwd = false;
        for line in lines.iter().take(20) {
            if let Ok(val) = serde_json::from_str::<Value>(line) {
                if let Some(c) = val
                    .get("cwd")
                    .or_else(|| val.get("workspace"))
                    .and_then(Value::as_str)
                {
                    if normalize_dir(c) == normalized_target {
                        matched_cwd = true;
                        break;
                    }
                }
            }
        }
        if !matched_cwd {
            continue;
        }

        let fallback_sid = path
            .parent()
            .and_then(|p| p.file_name())
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string();
        let (sid_opt, messages, _) =
            ChatTranscriptReader::parse_agy_transcript(&lines, Some(&fallback_sid), 40);
        let sid = sid_opt.unwrap_or(fallback_sid);
        if sid.is_empty() || messages.is_empty() {
            continue;
        }
        let title = messages
            .iter()
            .find(|m| m.role == ChatRole::User)
            .or_else(|| messages.first())
            .map(|m| truncate_preview(&m.text, 72))
            .unwrap_or_else(|| sid.clone());
        let last_preview = messages
            .iter()
            .rev()
            .find(|m| m.role == ChatRole::Assistant)
            .map(|m| truncate_preview(&m.text, 96));

        out.push(ResumableSessionSummary {
            is_current_session: current_session_id == Some(sid.as_str()),
            is_active_in_other_agent: active_session_ids.contains(&sid)
                && current_session_id != Some(sid.as_str()),
            id: sid,
            provider_id: "agy".to_string(),
            cwd: cwd.to_string(),
            title,
            last_message_preview: last_preview,
            updated_at: mtime,
            transcript_path: path.to_string_lossy().into_owned(),
        });
    }
    out
}

fn collect_jsonl_recursive(dir: &Path, depth: usize, out: &mut Vec<(PathBuf, DateTime<Utc>)>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() && depth > 0 {
            collect_jsonl_recursive(&path, depth - 1, out);
        } else if path.extension().and_then(|s| s.to_str()) == Some("jsonl") {
            if let Ok(mtime) = entry.metadata().and_then(|m| m.modified()) {
                out.push((path, mtime.into()));
            }
        }
    }
}

fn normalize_dir(raw: &str) -> String {
    let resolved = std::fs::canonicalize(raw)
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| raw.to_string());
    if resolved.len() > 1 {
        resolved.trim_end_matches(['/', '\\']).to_string()
    } else {
        resolved
    }
}

fn truncate_preview(text: &str, max_chars: usize) -> String {
    let first_line = text
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    if first_line.chars().count() <= max_chars {
        first_line.to_string()
    } else {
        format!("{}…", first_line.chars().take(max_chars).collect::<String>())
    }
}
