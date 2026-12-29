use crate::models::{project_label_for_cwd, user_home_dir, ProcessEntry, ProcessTreeNode};
use chrono::{DateTime, Duration, Utc};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
#[cfg(unix)]
use std::process::Command;

/// Cross-platform OS process scanner:
/// - macOS / Unix: `ps -axo pid,etime,comm,args`
/// - Windows: Win32 `CreateToolhelp32Snapshot`
pub struct ProcessScanner;

impl ProcessScanner {
    pub fn scan(now: DateTime<Utc>) -> Vec<ProcessEntry> {
        #[cfg(unix)]
        {
            let Ok(output) = Command::new("/bin/ps")
                .args(["-axo", "pid,etime,comm,args"])
                .output()
            else {
                return Vec::new();
            };
            if !output.status.success() {
                return Vec::new();
            }
            let text = String::from_utf8_lossy(&output.stdout);
            Self::parse_ps_output(&text, now)
        }
        #[cfg(target_os = "windows")]
        {
            let _ = now;
            scan_windows_processes()
        }
    }

    /// Parses raw stdout from BSD/POSIX `ps -axo pid,etime,comm,args`
    /// (also backwards-compatible with `pid,comm,args`).
    pub fn parse_ps_output(output: &str, now: DateTime<Utc>) -> Vec<ProcessEntry> {
        let self_pid = std::process::id() as i32;
        let mut results = Vec::new();

        for raw_line in output.lines() {
            let trimmed = raw_line.trim_start();
            if trimmed.is_empty() {
                continue;
            }
            let Some(pid_end) = trimmed.find(char::is_whitespace) else {
                continue;
            };
            let Ok(pid) = trimmed[..pid_end].parse::<i32>() else {
                continue;
            };
            if pid <= 0 || pid == self_pid {
                continue;
            }

            let mut cursor = trimmed[pid_end..].trim_start();
            if cursor.is_empty() {
                continue;
            }

            let mut started_at: Option<DateTime<Utc>> = None;
            if let Some(tok_end) = cursor.find(char::is_whitespace) {
                if let Some(elapsed_secs) = Self::parse_elapsed_seconds(&cursor[..tok_end]) {
                    started_at = Some(now - Duration::milliseconds((elapsed_secs * 1000.0) as i64));
                    cursor = cursor[tok_end..].trim_start();
                }
            }
            if cursor.is_empty() {
                continue;
            }

            let (comm, args) = if let Some(comm_end) = cursor.find(char::is_whitespace) {
                let c = cursor[..comm_end].to_string();
                let a = cursor[comm_end..].trim_start();
                let a_str = if a.is_empty() {
                    c.clone()
                } else {
                    a.to_string()
                };
                (c, a_str)
            } else {
                (cursor.to_string(), cursor.to_string())
            };

            results.push(ProcessEntry {
                pid,
                comm,
                args,
                started_at,
            });
        }

        results
    }

    /// Parses BSD/POSIX `ps` `etime` (`MM:SS`, `HH:MM:SS`, or `DD-HH:MM:SS`) into seconds.
    pub fn parse_elapsed_seconds(raw: &str) -> Option<f64> {
        if !raw.contains(':')
            || !raw
                .bytes()
                .all(|b| b.is_ascii_digit() || b == b':' || b == b'-')
        {
            return None;
        }
        let (days, time_part) = if let Some((d, rest)) = raw.split_once('-') {
            (d.parse::<f64>().ok()?, rest)
        } else {
            (0.0, raw)
        };
        let comps: Vec<f64> = time_part
            .split(':')
            .map(|c| c.parse::<f64>().ok())
            .collect::<Option<Vec<_>>>()?;
        match comps.len() {
            2 => Some(days * 86_400.0 + comps[0] * 60.0 + comps[1]),
            3 => Some(days * 86_400.0 + comps[0] * 3600.0 + comps[1] * 60.0 + comps[2]),
            _ => None,
        }
    }
}

#[cfg(target_os = "windows")]
fn scan_windows_processes() -> Vec<ProcessEntry> {
    use std::mem::size_of;
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
        TH32CS_SNAPPROCESS,
    };

    let self_pid = std::process::id() as i32;
    let mut entries = Vec::new();
    // SAFETY: Standard Win32 ToolHelp32 process enumeration with closed handle.
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE || snapshot.is_null() {
            return entries;
        }
        let mut pe: PROCESSENTRY32W = std::mem::zeroed();
        pe.dwSize = size_of::<PROCESSENTRY32W>() as u32;
        if Process32FirstW(snapshot, &mut pe) != 0 {
            loop {
                let pid = pe.th32ProcessID as i32;
                if pid > 0 && pid != self_pid {
                    let end = pe
                        .szExeFile
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(pe.szExeFile.len());
                    let name = String::from_utf16_lossy(&pe.szExeFile[..end]);
                    entries.push(ProcessEntry {
                        pid,
                        comm: name.clone(),
                        args: name,
                        started_at: None,
                    });
                }
                if Process32NextW(snapshot, &mut pe) == 0 {
                    break;
                }
            }
        }
        CloseHandle(snapshot);
    }
    entries
}

/// Process tree snapshot & ancestor/descendant resolution (macOS/Unix `ps`, Windows ToolHelp32).
pub struct ProcessTreeResolver;

impl ProcessTreeResolver {
    pub fn capture_table() -> HashMap<i32, ProcessTreeNode> {
        #[cfg(unix)]
        {
            let Ok(output) = Command::new("/bin/ps")
                .args(["-axo", "pid,ppid,comm,args"])
                .output()
            else {
                return HashMap::new();
            };
            if !output.status.success() {
                return HashMap::new();
            }
            let text = String::from_utf8_lossy(&output.stdout);
            Self::parse(&text)
        }
        #[cfg(target_os = "windows")]
        {
            capture_windows_tree()
        }
    }

    pub fn parse(output: &str) -> HashMap<i32, ProcessTreeNode> {
        let mut table = HashMap::new();
        for raw_line in output.lines() {
            let trimmed = raw_line.trim_start();
            let Some(pid_end) = trimmed.find(char::is_whitespace) else {
                continue;
            };
            let Ok(pid) = trimmed[..pid_end].parse::<i32>() else {
                continue;
            };
            let rest1 = trimmed[pid_end..].trim_start();
            let Some(ppid_end) = rest1.find(char::is_whitespace) else {
                continue;
            };
            let Ok(ppid) = rest1[..ppid_end].parse::<i32>() else {
                continue;
            };
            let rest2 = rest1[ppid_end..].trim_start();
            if rest2.is_empty() {
                continue;
            }
            let (comm, args) = if let Some(comm_end) = rest2.find(char::is_whitespace) {
                let c = rest2[..comm_end].to_string();
                let a = rest2[comm_end..].trim_start();
                (
                    c.clone(),
                    if a.is_empty() { c } else { a.to_string() },
                )
            } else {
                (rest2.to_string(), rest2.to_string())
            };
            table.insert(
                pid,
                ProcessTreeNode {
                    pid,
                    ppid,
                    comm,
                    args,
                },
            );
        }
        table
    }

    /// Walks upward from `pid` through `ppid` links (cycle-safe, max depth 64).
    pub fn ancestors(pid: i32, table: &HashMap<i32, ProcessTreeNode>) -> Vec<ProcessTreeNode> {
        let mut out = Vec::new();
        let mut visited = HashSet::new();
        visited.insert(pid);
        let mut current = pid;
        for _ in 0..64 {
            let Some(node) = table.get(&current) else {
                break;
            };
            if node.ppid <= 1 || !visited.insert(node.ppid) {
                break;
            }
            if let Some(parent) = table.get(&node.ppid) {
                out.push(parent.clone());
                current = parent.pid;
            } else {
                break;
            }
        }
        out
    }

    /// Returns all descendants of `root_pid` in bottom-up (leaf-first) order, cycle-safe.
    pub fn descendants(
        root_pid: i32,
        table: &HashMap<i32, ProcessTreeNode>,
    ) -> Vec<ProcessTreeNode> {
        if root_pid <= 1 {
            return Vec::new();
        }
        let mut children_by_parent: HashMap<i32, Vec<&ProcessTreeNode>> = HashMap::new();
        for node in table.values() {
            if node.pid > 1 && node.ppid > 1 {
                children_by_parent.entry(node.ppid).or_default().push(node);
            }
        }
        let mut visited = HashSet::new();
        visited.insert(root_pid);
        let mut queue = VecDeque::new();
        queue.push_back(root_pid);
        let mut bfs = Vec::new();

        while let Some(parent) = queue.pop_front() {
            if let Some(children) = children_by_parent.get(&parent) {
                for child in children {
                    if visited.insert(child.pid) {
                        bfs.push((*child).clone());
                        queue.push_back(child.pid);
                    }
                }
            }
        }
        bfs.reverse();
        bfs
    }

    pub fn find_host_app_pid(
        agent_pid: i32,
        gui_app_pids: &HashSet<i32>,
        table: &HashMap<i32, ProcessTreeNode>,
    ) -> Option<i32> {
        let direct = Self::ancestors(agent_pid, table);
        if let Some(host) = direct.iter().find(|n| gui_app_pids.contains(&n.pid)) {
            return Some(host.pid);
        }
        let is_mux = |n: &ProcessTreeNode| {
            let base = n.comm_basename();
            base.contains("tmux") || base == "screen"
        };
        if !direct.iter().any(is_mux) {
            return None;
        }
        for client in table.values().filter(|n| {
            let base = n.comm_basename();
            base == "tmux" || base == "screen"
        }) {
            if let Some(host) = Self::ancestors(client.pid, table)
                .into_iter()
                .find(|n| gui_app_pids.contains(&n.pid))
            {
                return Some(host.pid);
            }
        }
        None
    }
}

#[cfg(target_os = "windows")]
fn capture_windows_tree() -> HashMap<i32, ProcessTreeNode> {
    use std::mem::size_of;
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
        TH32CS_SNAPPROCESS,
    };

    let mut table = HashMap::new();
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE || snapshot.is_null() {
            return table;
        }
        let mut pe: PROCESSENTRY32W = std::mem::zeroed();
        pe.dwSize = size_of::<PROCESSENTRY32W>() as u32;
        if Process32FirstW(snapshot, &mut pe) != 0 {
            loop {
                let pid = pe.th32ProcessID as i32;
                let ppid = pe.th32ParentProcessID as i32;
                if pid > 0 {
                    let end = pe
                        .szExeFile
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(pe.szExeFile.len());
                    let name = String::from_utf16_lossy(&pe.szExeFile[..end]);
                    table.insert(
                        pid,
                        ProcessTreeNode {
                            pid,
                            ppid,
                            comm: name.clone(),
                            args: name,
                        },
                    );
                }
                if Process32NextW(snapshot, &mut pe) == 0 {
                    break;
                }
            }
        }
        CloseHandle(snapshot);
    }
    table
}

/// Resolves current working directory for external processes (`lsof` on macOS, `/proc` on Linux).
pub struct CwdResolver;

impl CwdResolver {
    pub fn resolve_cwds(pids: &[i32]) -> HashMap<i32, String> {
        if pids.is_empty() {
            return HashMap::new();
        }
        #[cfg(target_os = "macos")]
        {
            let pid_csv = pids
                .iter()
                .map(|p| p.to_string())
                .collect::<Vec<_>>()
                .join(",");
            let Ok(output) = Command::new("/usr/sbin/lsof")
                .args(["-a", "-d", "cwd", "-p", &pid_csv, "-Fn"])
                .output()
            else {
                return HashMap::new();
            };
            if !output.status.success() {
                return HashMap::new();
            }
            Self::parse_lsof_output(&String::from_utf8_lossy(&output.stdout))
        }
        #[cfg(target_os = "linux")]
        {
            let mut map = HashMap::new();
            for &pid in pids {
                if let Ok(path) = std::fs::read_link(format!("/proc/{pid}/cwd")) {
                    map.insert(pid, path.to_string_lossy().into_owned());
                }
            }
            map
        }
        #[cfg(target_os = "windows")]
        {
            let _ = pids;
            HashMap::new()
        }
    }

    pub fn parse_lsof_output(output: &str) -> HashMap<i32, String> {
        let mut map = HashMap::new();
        let mut current_pid: Option<i32> = None;
        for line in output.lines() {
            if let Some(rest) = line.strip_prefix('p') {
                current_pid = rest.trim().parse::<i32>().ok();
            } else if let Some(rest) = line.strip_prefix('n') {
                if let Some(pid) = current_pid {
                    let path = rest.trim();
                    if !path.is_empty() {
                        map.insert(pid, path.to_string());
                    }
                }
            }
        }
        map
    }

    pub fn project_label(cwd: Option<&str>, fallback_pid: i32) -> String {
        project_label_for_cwd(cwd, fallback_pid)
    }
}

// MARK: - Provider Matchers & Subcommand-Position Exclusions

/// Claude Code process matcher + project path encoder + same-repo session isolation.
pub struct ClaudeAgentProvider {
    pub projects_root: PathBuf,
}

impl Default for ClaudeAgentProvider {
    fn default() -> Self {
        Self {
            projects_root: user_home_dir().join(".claude").join("projects"),
        }
    }
}

impl ClaudeAgentProvider {
    pub fn with_projects_root(projects_root: PathBuf) -> Self {
        Self { projects_root }
    }

    pub fn matches(entry: &ProcessEntry) -> bool {
        let base = entry.comm_basename();
        let lower_args = normalized_args(&entry.args);
        let is_claude = base == "claude"
            || (base == "node"
                && (lower_args.contains("/claude") || lower_args.contains("claude-code")));
        if !is_claude {
            return false;
        }
        // Exclude AgentPet-managed structured workers (`--output-format stream-json`).
        if lower_args.contains("--output-format") && lower_args.contains("stream-json") {
            return false;
        }
        true
    }

    pub fn encode_project_path(cwd: &str) -> String {
        cwd.chars()
            .map(|ch| {
                if ch.is_ascii_alphanumeric() || ch == '-' {
                    ch
                } else {
                    '-'
                }
            })
            .collect()
    }

    /// Extracts an explicit `--session-id <id>` or `--session-id=<id>` flag from launch args.
    pub fn explicit_session_id(args: &str) -> Option<String> {
        extract_flag_value(args, "--session-id")
    }

    /// Extracts an explicit `--resume <id>` or `--session-id <id>` flag from launch args.
    pub fn explicit_bound_session_id(args: &str) -> Option<String> {
        extract_flag_value(args, "--session-id").or_else(|| extract_flag_value(args, "--resume"))
    }

    pub fn locate_latest_project_log(
        &self,
        cwd: Option<&str>,
        started_at: Option<DateTime<Utc>>,
        launch_args: &str,
    ) -> Option<PathBuf> {
        let cwd = cwd.map(str::trim).filter(|s| !s.is_empty())?;
        let encoded = Self::encode_project_path(cwd);
        let project_dir = self.projects_root.join(encoded);
        if !project_dir.is_dir() {
            return None;
        }

        // 1. Exact `--session-id` / `--resume` match (never fall back to another session's JSONL!).
        if let Some(bound_sid) = Self::explicit_bound_session_id(launch_args) {
            let exact = project_dir.join(format!("{bound_sid}.jsonl"));
            return exact.is_file().then_some(exact);
        }

        // 2. Scan candidate `.jsonl` files, filtering out agent-* sidecars and older-created logs
        //    when `started_at` indicates a brand-new process in a busy repo.
        let mut best: Option<(PathBuf, std::time::SystemTime)> = None;
        let Ok(entries) = std::fs::read_dir(&project_dir) else {
            return None;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) != Some("jsonl") {
                continue;
            }
            let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("");
            if stem.starts_with("agent-") {
                continue;
            }
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            let Ok(mtime) = meta.modified() else {
                continue;
            };

            if let Some(proc_start) = started_at {
                // Reject files created well before this fresh process started (prevents stealing
                // a long-running manager's actively-written JSONL in the same repo).
                if let Ok(created) = meta.created() {
                    let created_dt: DateTime<Utc> = created.into();
                    if created_dt < proc_start - Duration::seconds(15) {
                        continue;
                    }
                }
                let mtime_dt: DateTime<Utc> = mtime.into();
                if mtime_dt < proc_start - Duration::seconds(5) {
                    continue;
                }
            }

            if best.as_ref().map(|(_, t)| mtime > *t).unwrap_or(true) {
                best = Some((path, mtime));
            }
        }
        best.map(|(p, _)| p)
    }
}

/// Codex CLI process matcher excluding `codex app-server` only in subcommand position.
pub struct CodexAgentProvider;

impl CodexAgentProvider {
    pub fn matches(entry: &ProcessEntry) -> bool {
        let base = entry.comm_basename();
        let lower_args = normalized_args(&entry.args);
        let is_codex = base == "codex"
            || (base == "node" && (lower_args.contains("/codex") || lower_args.contains("@openai/codex")));
        if !is_codex {
            return false;
        }
        if first_subcommand(&entry.args, "codex").as_deref() == Some("app-server") {
            return false;
        }
        true
    }
}

/// Antigravity (`agy`) CLI process matcher excluding `agy acp` only in subcommand position
/// (never false-excluding paths or prompt arguments containing the word `"acp"`).
pub struct AgyAgentProvider;

impl AgyAgentProvider {
    pub fn matches(entry: &ProcessEntry) -> bool {
        let base = entry.comm_basename();
        let lower_args = normalized_args(&entry.args);
        let is_agy = base == "agy"
            || (base == "node"
                && (lower_args.contains("/agy") || lower_args.contains("antigravity")));
        if !is_agy {
            return false;
        }
        if first_subcommand(&entry.args, "agy").as_deref() == Some("acp") {
            return false;
        }
        true
    }
}

fn normalized_args(args: &str) -> String {
    args.replace('\\', "/").to_lowercase()
}

/// Returns the first non-flag positional token after the CLI executable (subcommand position),
/// skipping `--flag value` pairs so flags like `--model pro` don't mask `acp` or `app-server`.
fn first_subcommand(args: &str, cli_name: &str) -> Option<String> {
    let tokens: Vec<&str> = args.split_whitespace().collect();
    if tokens.is_empty() {
        return None;
    }
    // Locate the CLI token (could be index 0 for `agy ...` or index 1 for `node /path/to/agy ...`).
    let start_idx = tokens
        .iter()
        .position(|tok| {
            let base = tok
                .rsplit(['/', '\\'])
                .next()
                .unwrap_or(tok)
                .to_lowercase();
            let stripped = base.strip_suffix(".exe").unwrap_or(&base);
            stripped == cli_name
        })
        .map(|i| i + 1)
        .unwrap_or(1);

    let mut i = start_idx;
    while i < tokens.len() {
        let tok = tokens[i];
        if tok == "--" {
            return None;
        }
        if tok.starts_with('-') {
            // Skip value for known value-taking flags when not using `=`.
            if !tok.contains('=')
                && matches!(
                    tok,
                    "-m" | "--model"
                        | "-C"
                        | "--cd"
                        | "--cwd"
                        | "--sandbox"
                        | "--ask-for-approval"
                        | "--profile"
                        | "-p"
                        | "--prompt"
                        | "--resume"
                        | "--session-id"
                )
            {
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        return Some(tok.to_lowercase());
    }
    None
}

fn extract_flag_value(args: &str, flag: &str) -> Option<String> {
    let prefix = format!("{flag}=");
    let tokens: Vec<&str> = args.split_whitespace().collect();
    for (idx, tok) in tokens.iter().enumerate() {
        if let Some(val) = tok.strip_prefix(&prefix) {
            let trimmed = val.trim_matches(['"', '\'']);
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
        if *tok == flag {
            if let Some(next) = tokens.get(idx + 1) {
                let trimmed = next.trim_matches(['"', '\'']);
                if !trimmed.is_empty() && !trimmed.starts_with('-') {
                    return Some(trimmed.to_string());
                }
            }
        }
    }
    None
}
