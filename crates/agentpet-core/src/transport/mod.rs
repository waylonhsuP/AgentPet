pub mod agy;
pub mod claude;
pub mod codex;
pub mod jsonrpc;
pub mod ndjson_subprocess;
pub mod registry;

use crate::models::{AgentPermissionMode, WorkerEvent, WorkerTransportError};
use async_trait::async_trait;
use std::path::{Path, PathBuf};
use tokio::sync::mpsc;

pub use agy::AgyAcpTransport;
pub use claude::ClaudeStreamJsonTransport;
pub use codex::CodexAppServerTransport;
pub use jsonrpc::{JsonRpcId, StdioJsonRpcClient};
pub use ndjson_subprocess::NdjsonSubprocess;
pub use registry::{
    RegistryNotification, StructuredWorkerRegistry, StructuredWorkerSnapshot, TransportFactory,
};

/// Unified abstraction over structured CLI worker transports:
/// - `claude -p --input-format stream-json --output-format stream-json`
/// - `codex app-server` (JSON-RPC 2.0)
/// - `agy acp` (JSON-RPC 2.0)
#[async_trait]
pub trait AgentWorkerTransport: Send + Sync {
    fn provider_id(&self) -> &str;
    fn pid(&self) -> Option<i32>;
    fn session_id(&self) -> Option<String>;

    /// Takes the event receiver stream for this transport (called once by `StructuredWorkerRegistry`).
    fn take_event_receiver(&self) -> Option<mpsc::UnboundedReceiver<WorkerEvent>>;

    async fn start(
        &self,
        cwd: &str,
        model: Option<&str>,
        initial_prompt: Option<&str>,
    ) -> Result<(), WorkerTransportError>;

    async fn send(&self, prompt: &str) -> Result<(), WorkerTransportError>;

    async fn respond_approval(
        &self,
        request_id: &str,
        allow: bool,
    ) -> Result<(), WorkerTransportError>;

    async fn set_permission_mode(
        &self,
        _mode: AgentPermissionMode,
    ) -> Result<(), WorkerTransportError> {
        Ok(())
    }

    async fn stop(&self, force: bool) -> Result<(), WorkerTransportError>;
}

/// Builds the ordered list of candidate executable filenames for Windows `PATH` lookup.
///
/// - When `name` has no file extension (e.g. `"claude"`, `"codex"`, `"agy"`), prioritizes
///   `.exe`, `.cmd`, `.bat`, `.com` (plus any additional `PATHEXT` entries) BEFORE the bare
///   extensionless name so Windows never picks an npm POSIX shell shim over `.cmd`/`.exe`.
/// - When `name` already includes an extension (e.g. `"wt.exe"`), tries `name` first.
pub fn windows_executable_candidates(name: &str, pathext: Option<&str>) -> Vec<String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }

    let file_part = trimmed.rsplit(['/', '\\']).next().unwrap_or(trimmed);
    let has_extension = matches!(
        file_part.rfind('.'),
        Some(dot) if dot > 0 && dot + 1 < file_part.len()
    );

    if has_extension {
        return vec![trimmed.to_string()];
    }

    let raw_pathext = pathext
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(".exe;.cmd;.bat;.com");

    let parsed_exts: Vec<String> = raw_pathext
        .split(';')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| {
            if s.starts_with('.') {
                s.to_string()
            } else {
                format!(".{s}")
            }
        })
        .collect();

    const PREFERRED: &[&str] = &[".exe", ".cmd", ".bat", ".com"];
    let mut ordered_exts: Vec<String> = Vec::new();
    let mut seen_lower: Vec<String> = Vec::new();

    // 1. Place preferred executable extensions (.exe, .cmd, .bat, .com) first.
    for pref in PREFERRED {
        let matched = parsed_exts
            .iter()
            .find(|e| e.eq_ignore_ascii_case(pref))
            .cloned()
            .unwrap_or_else(|| (*pref).to_string());
        let lower = matched.to_lowercase();
        if !seen_lower.contains(&lower) {
            seen_lower.push(lower.clone());
            ordered_exts.push(lower);
            if matched != *pref {
                ordered_exts.push(matched);
            }
        }
    }

    // 2. Append any remaining PATHEXT entries in their original order.
    for ext in parsed_exts {
        let lower = ext.to_lowercase();
        if !seen_lower.contains(&lower) {
            seen_lower.push(lower.clone());
            ordered_exts.push(lower.clone());
            if ext != lower {
                ordered_exts.push(ext);
            }
        }
    }

    let mut candidates: Vec<String> = ordered_exts
        .into_iter()
        .map(|ext| format!("{trimmed}{ext}"))
        .collect();
    // Fallback to bare name last (only if no Windows executable extension matched).
    candidates.push(trimmed.to_string());
    candidates
}

/// Returns common Windows user-space CLI installation directories to check after `PATH`
/// (`%LOCALAPPDATA%\agy\bin`, `%APPDATA%\npm`, `%USERPROFILE%\.local\bin`, `%USERPROFILE%\.cargo\bin`),
/// deduplicated case-insensitively.
pub fn windows_fallback_search_dirs(
    local_app_data: Option<&std::ffi::OsStr>,
    app_data: Option<&std::ffi::OsStr>,
    user_profile: Option<&std::ffi::OsStr>,
) -> Vec<PathBuf> {
    let mut raw: Vec<PathBuf> = Vec::new();
    if let Some(dir) = local_app_data.filter(|v| !v.is_empty()) {
        raw.push(PathBuf::from(dir).join("agy").join("bin"));
    }
    if let Some(dir) = app_data.filter(|v| !v.is_empty()) {
        raw.push(PathBuf::from(dir).join("npm"));
    }
    if let Some(dir) = user_profile.filter(|v| !v.is_empty()) {
        let base = PathBuf::from(dir);
        raw.push(base.join(".local").join("bin"));
        raw.push(base.join(".cargo").join("bin"));
    }

    let mut deduped: Vec<PathBuf> = Vec::new();
    for dir in raw {
        let exists = deduped
            .iter()
            .any(|d| d.to_string_lossy().eq_ignore_ascii_case(&dir.to_string_lossy()));
        if !exists {
            deduped.push(dir);
        }
    }
    deduped
}

/// Cross-platform executable resolver checking `PATH` and common macOS/Windows install locations.
pub fn resolve_executable(name: &str) -> Option<PathBuf> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return None;
    }

    let direct = Path::new(trimmed);
    if direct.is_absolute() {
        #[cfg(target_os = "windows")]
        {
            let pathext = std::env::var("PATHEXT").ok();
            for candidate in windows_executable_candidates(trimmed, pathext.as_deref()) {
                let path = PathBuf::from(candidate);
                if is_executable_file(&path) {
                    return Some(path);
                }
            }
            return None;
        }
        #[cfg(not(target_os = "windows"))]
        {
            if is_executable_file(direct) {
                return Some(direct.to_path_buf());
            }
        }
    }

    let mut search_dirs: Vec<PathBuf> = Vec::new();
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            if !dir.as_os_str().is_empty() {
                search_dirs.push(dir);
            }
        }
    }

    #[cfg(unix)]
    {
        let home = crate::models::user_home_dir();
        for extra in [
            PathBuf::from("/opt/homebrew/bin"),
            PathBuf::from("/usr/local/bin"),
            PathBuf::from("/usr/bin"),
            PathBuf::from("/bin"),
            home.join(".local/bin"),
            home.join(".npm-global/bin"),
            home.join(".cargo/bin"),
        ] {
            if !search_dirs.contains(&extra) {
                search_dirs.push(extra);
            }
        }
    }

    #[cfg(target_os = "windows")]
    {
        let extra_dirs = windows_fallback_search_dirs(
            std::env::var_os("LOCALAPPDATA").as_deref(),
            std::env::var_os("APPDATA").as_deref(),
            std::env::var_os("USERPROFILE").as_deref(),
        );
        for extra in extra_dirs {
            let already_present = search_dirs.iter().any(|existing| {
                existing
                    .to_string_lossy()
                    .eq_ignore_ascii_case(&extra.to_string_lossy())
            });
            if !already_present {
                search_dirs.push(extra);
            }
        }
    }

    #[cfg(target_os = "windows")]
    let candidate_names: Vec<String> = {
        let pathext = std::env::var("PATHEXT").ok();
        windows_executable_candidates(trimmed, pathext.as_deref())
    };

    #[cfg(not(target_os = "windows"))]
    let candidate_names: Vec<String> = vec![trimmed.to_string()];

    for dir in search_dirs {
        for cand_name in &candidate_names {
            let candidate = dir.join(cand_name);
            if is_executable_file(&candidate) {
                return Some(candidate);
            }
        }
    }
    None
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        (meta.permissions().mode() & 0o111) != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Checks whether a process with `pid` is currently alive.
pub fn is_process_alive(pid: i32) -> bool {
    if pid <= 1 {
        return false;
    }
    #[cfg(unix)]
    {
        // SAFETY: `kill(pid, 0)` only checks process existence without sending a signal.
        let rc = unsafe { libc::kill(pid, 0) };
        if rc == 0 {
            return true;
        }
        std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
    }
    #[cfg(target_os = "windows")]
    {
        use windows_sys::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
        use windows_sys::Win32::System::Threading::{
            GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
        };
        // SAFETY: Win32 OpenProcess + GetExitCodeProcess with handle properly closed.
        unsafe {
            let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid as u32);
            if handle.is_null() {
                return false;
            }
            let mut exit_code: u32 = 0;
            let ok = GetExitCodeProcess(handle, &mut exit_code);
            CloseHandle(handle);
            ok != 0 && exit_code == STILL_ACTIVE as u32
        }
    }
}
