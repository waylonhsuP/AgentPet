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
pub use registry::{StructuredWorkerRegistry, StructuredWorkerSnapshot, TransportFactory};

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

/// Cross-platform executable resolver checking `PATH` and common macOS/Windows install locations.
pub fn resolve_executable(name: &str) -> Option<PathBuf> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return None;
    }

    let direct = Path::new(trimmed);
    if direct.is_absolute() && is_executable_file(direct) {
        return Some(direct.to_path_buf());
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
    let extensions: Vec<String> = {
        let pathext = std::env::var("PATHEXT")
            .unwrap_or_else(|_| ".COM;.EXE;.BAT;.CMD".to_string());
        let mut exts: Vec<String> = vec![String::new()];
        for ext in pathext.split(';') {
            let trimmed_ext = ext.trim();
            if !trimmed_ext.is_empty() {
                exts.push(trimmed_ext.to_string());
                exts.push(trimmed_ext.to_lowercase());
            }
        }
        exts
    };

    #[cfg(not(target_os = "windows"))]
    let extensions: Vec<String> = vec![String::new()];

    for dir in search_dirs {
        for ext in &extensions {
            let candidate = if ext.is_empty() {
                dir.join(trimmed)
            } else {
                dir.join(format!("{trimmed}{ext}"))
            };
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
