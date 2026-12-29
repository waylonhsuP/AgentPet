use crate::models::WorkerTransportError;
use serde_json::Value;
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::Mutex as AsyncMutex;
use tokio::task::JoinHandle;

/// Maximum buffered bytes without a newline on stdout (4 MiB) to prevent unbounded memory growth.
pub const MAX_STDOUT_BUFFER_BYTES: usize = 4 * 1024 * 1024;
const MAX_STDERR_TAIL_BYTES: usize = 4096;

pub type LineCallback = Arc<dyn Fn(String) + Send + Sync>;
pub type ExitCallback = Arc<dyn Fn(i32) + Send + Sync>;

#[cfg(target_os = "windows")]
struct WindowsJobGuard {
    handle: windows_sys::Win32::Foundation::HANDLE,
}

#[cfg(target_os = "windows")]
// SAFETY: Win32 Job Object HANDLE is thread-safe for assignment, termination, and CloseHandle.
unsafe impl Send for WindowsJobGuard {}
#[cfg(target_os = "windows")]
unsafe impl Sync for WindowsJobGuard {}

#[cfg(target_os = "windows")]
impl WindowsJobGuard {
    fn create_and_assign(child_raw_handle: windows_sys::Win32::Foundation::HANDLE) -> Option<Self> {
        use std::mem::{size_of, zeroed};
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::System::JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
            SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        };

        // SAFETY: Standard Win32 Job Object setup with KILL_ON_JOB_CLOSE.
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if job.is_null() {
                return None;
            }
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            let set_ok = SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                &info as *const _ as *const _,
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            );
            if set_ok == 0 {
                CloseHandle(job);
                return None;
            }
            let assign_ok = AssignProcessToJobObject(job, child_raw_handle);
            if assign_ok == 0 {
                CloseHandle(job);
                return None;
            }
            Some(Self { handle: job })
        }
    }

    fn terminate(&self) {
        use windows_sys::Win32::System::JobObjects::TerminateJobObject;
        // SAFETY: `self.handle` is a valid job handle until Drop.
        unsafe {
            let _ = TerminateJobObject(self.handle, 1);
        }
    }
}

#[cfg(target_os = "windows")]
impl Drop for WindowsJobGuard {
    fn drop(&mut self) {
        use windows_sys::Win32::Foundation::CloseHandle;
        // SAFETY: Closing the job object handle kills any remaining processes due to KILL_ON_JOB_CLOSE.
        unsafe {
            if !self.handle.is_null() {
                CloseHandle(self.handle);
                self.handle = std::ptr::null_mut();
            }
        }
    }
}

struct SharedState {
    pid: Option<i32>,
    started: bool,
    stopped: bool,
    stderr_tail: String,
    #[cfg(target_os = "windows")]
    job: Option<WindowsJobGuard>,
}

/// Shared cross-platform NDJSON subprocess wrapper used by `StdioJsonRpcClient` and
/// `ClaudeStreamJsonTransport`.
///
/// Guarantees:
/// - 4 MiB line buffer cap on stdout so runaway output without newlines cannot OOM the process.
/// - Complete EOF stdout tail draining before `on_exit` is ever invoked (no dropped final frames).
/// - Clean process-tree teardown: Unix `setsid()` process group + descendant signals & wait;
///   Windows Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) + `TerminateJobObject`.
pub struct NdjsonSubprocess {
    state: Arc<Mutex<SharedState>>,
    stdin: Arc<AsyncMutex<Option<ChildStdin>>>,
    wait_task: AsyncMutex<Option<JoinHandle<()>>>,
    kill_tx: Mutex<Option<tokio::sync::oneshot::Sender<bool>>>,
}

impl Default for NdjsonSubprocess {
    fn default() -> Self {
        Self::new()
    }
}

impl NdjsonSubprocess {
    pub fn new() -> Self {
        Self {
            state: Arc::new(Mutex::new(SharedState {
                pid: None,
                started: false,
                stopped: false,
                stderr_tail: String::new(),
                #[cfg(target_os = "windows")]
                job: None,
            })),
            stdin: Arc::new(AsyncMutex::new(None)),
            wait_task: AsyncMutex::new(None),
            kill_tx: Mutex::new(None),
        }
    }

    pub fn pid(&self) -> Option<i32> {
        self.state.lock().unwrap().pid
    }

    pub fn is_running(&self) -> bool {
        let s = self.state.lock().unwrap();
        s.started && !s.stopped
    }

    pub fn recent_stderr(&self) -> String {
        self.state.lock().unwrap().stderr_tail.clone()
    }

    pub async fn start(
        &self,
        executable: &Path,
        arguments: &[String],
        cwd: &str,
        label: &str,
        on_line: LineCallback,
        on_exit: ExitCallback,
    ) -> Result<(), WorkerTransportError> {
        let cwd_path = Path::new(cwd);
        if cwd.is_empty() || !cwd_path.is_dir() {
            return Err(WorkerTransportError::InvalidDirectory(cwd.to_string()));
        }

        {
            let mut s = self.state.lock().unwrap();
            if s.started {
                return Ok(());
            }
            s.started = true;
            s.stopped = false;
        }

        let mut cmd = Command::new(executable);
        cmd.args(arguments)
            .current_dir(cwd_path)
            .env("NO_COLOR", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        #[cfg(unix)]
        {
            // Place the child into its own session & process group (`pgid == pid`) so `stop()`
            // can signal the entire process group cleanly without affecting AgentPet itself.
            // SAFETY: `setsid()` is async-signal-safe and called in the child before exec.
            unsafe {
                cmd.pre_exec(|| {
                    libc::setsid();
                    Ok(())
                });
            }
        }

        #[cfg(target_os = "windows")]
        {
            use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child: Child = match cmd.spawn() {
            Ok(c) => c,
            Err(err) => {
                let mut s = self.state.lock().unwrap();
                s.started = false;
                s.stopped = true;
                return Err(WorkerTransportError::ProtocolError(format!(
                    "無法啟動 {label}：{err}"
                )));
            }
        };

        let child_pid = child.id().map(|id| id as i32);

        #[cfg(target_os = "windows")]
        let job_guard = child.raw_handle().and_then(|raw| {
            WindowsJobGuard::create_and_assign(raw as windows_sys::Win32::Foundation::HANDLE)
        });

        let child_stdin = child.stdin.take();
        let child_stdout = child.stdout.take();
        let child_stderr = child.stderr.take();

        {
            let mut s = self.state.lock().unwrap();
            s.pid = child_pid;
            #[cfg(target_os = "windows")]
            {
                s.job = job_guard;
            }
        }
        *self.stdin.lock().await = child_stdin;

        // Spawn stdout NDJSON reader task that drains completely to EOF before finishing.
        let stdout_handle = tokio::spawn(async move {
            let Some(mut reader) = child_stdout else {
                return;
            };
            let mut buffer: Vec<u8> = Vec::with_capacity(8192);
            let mut chunk = [0u8; 8192];
            loop {
                match reader.read(&mut chunk).await {
                    Ok(0) => break,
                    Ok(n) => {
                        let lines = append_and_extract_lines(&mut buffer, &chunk[..n]);
                        for line in lines {
                            on_line(line);
                        }
                    }
                    Err(_) => break,
                }
            }
            // Flush any trailing bytes lacking a final '\n' before signalling completion.
            if !buffer.is_empty() {
                let remainder = String::from_utf8_lossy(&buffer).trim().to_string();
                if !remainder.is_empty() {
                    on_line(remainder);
                }
            }
        });

        // Spawn stderr tail collector task.
        let state_for_stderr = Arc::clone(&self.state);
        let stderr_handle = tokio::spawn(async move {
            let Some(mut reader) = child_stderr else {
                return;
            };
            let mut chunk = [0u8; 4096];
            loop {
                match reader.read(&mut chunk).await {
                    Ok(0) => break,
                    Ok(n) => {
                        let text = String::from_utf8_lossy(&chunk[..n]);
                        let mut s = state_for_stderr.lock().unwrap();
                        s.stderr_tail.push_str(&text);
                        if s.stderr_tail.len() > MAX_STDERR_TAIL_BYTES {
                            let mut start = s.stderr_tail.len() - MAX_STDERR_TAIL_BYTES;
                            while start < s.stderr_tail.len()
                                && !s.stderr_tail.is_char_boundary(start)
                            {
                                start += 1;
                            }
                            s.stderr_tail.drain(..start);
                        }
                    }
                    Err(_) => break,
                }
            }
        });

        let (kill_tx, mut kill_rx) = tokio::sync::oneshot::channel::<bool>();
        *self.kill_tx.lock().unwrap() = Some(kill_tx);

        let state_for_wait = Arc::clone(&self.state);
        let stdin_for_wait = Arc::clone(&self.stdin);
        let waiter = tokio::spawn(async move {
            let exit_code: i32 = tokio::select! {
                status = child.wait() => {
                    status.ok().and_then(|s| s.code()).unwrap_or(-1)
                }
                force_req = &mut kill_rx => {
                    let force = force_req.unwrap_or(true);
                    // Close stdin first to give the child a clean EOF signal.
                    {
                        let mut guard = stdin_for_wait.lock().await;
                        *guard = None;
                    }
                    terminate_child_tree(&mut child, child_pid, force, &state_for_wait).await
                }
            };

            // CRITICAL: Always wait for stdout reader to finish draining OS pipe buffer to EOF
            // BEFORE marking stopped and firing `on_exit`, preventing lost tail frames.
            let _ = tokio::time::timeout(Duration::from_secs(2), stdout_handle).await;
            let _ = tokio::time::timeout(Duration::from_millis(300), stderr_handle).await;

            {
                let mut guard = stdin_for_wait.lock().await;
                *guard = None;
            }
            {
                let mut s = state_for_wait.lock().unwrap();
                s.stopped = true;
                #[cfg(target_os = "windows")]
                {
                    s.job = None;
                }
            }
            on_exit(exit_code);
        });

        *self.wait_task.lock().await = Some(waiter);
        Ok(())
    }

    pub async fn write_json_line(
        &self,
        object: &Value,
        error_label: &str,
    ) -> Result<(), WorkerTransportError> {
        if !self.is_running() {
            return Err(WorkerTransportError::AlreadyStopped);
        }
        let mut bytes = serde_json::to_vec(object).map_err(|e| {
            WorkerTransportError::ProtocolError(format!("序列化 {error_label} 失敗：{e}"))
        })?;
        bytes.push(b'\n');

        let mut guard = self.stdin.lock().await;
        let Some(stdin) = guard.as_mut() else {
            return Err(WorkerTransportError::AlreadyStopped);
        };
        stdin.write_all(&bytes).await.map_err(|e| {
            WorkerTransportError::ProtocolError(format!("寫入 {error_label} 失敗：{e}"))
        })?;
        stdin.flush().await.map_err(|e| {
            WorkerTransportError::ProtocolError(format!("刷新 {error_label} 失敗：{e}"))
        })?;
        Ok(())
    }

    pub async fn stop(&self, force: bool) {
        {
            let mut s = self.state.lock().unwrap();
            s.stopped = true;
        }
        // Close stdin immediately.
        {
            let mut guard = self.stdin.lock().await;
            *guard = None;
        }
        if let Some(tx) = self.kill_tx.lock().unwrap().take() {
            let _ = tx.send(force);
        }
        if let Some(handle) = self.wait_task.lock().await.take() {
            let _ = tokio::time::timeout(Duration::from_secs(5), handle).await;
        }
    }
}

impl Drop for NdjsonSubprocess {
    fn drop(&mut self) {
        if let Some(tx) = self.kill_tx.lock().unwrap().take() {
            let _ = tx.send(true);
        }
        #[cfg(unix)]
        {
            let active_pid = {
                let s = self.state.lock().unwrap();
                if !s.stopped {
                    s.pid.filter(|&p| p > 1)
                } else {
                    None
                }
            };
            if let Some(pid) = active_pid {
                // SAFETY: Signal process group created with setsid() on drop only while still running.
                unsafe {
                    libc::kill(-pid, libc::SIGKILL);
                }
            }
        }
    }
}

/// Pure helper appending `chunk` to `buffer`, extracting trimmed non-empty newline-delimited
/// lines, and dropping oversized unterminated buffers exceeding `MAX_STDOUT_BUFFER_BYTES`.
pub fn append_and_extract_lines(buffer: &mut Vec<u8>, chunk: &[u8]) -> Vec<String> {
    buffer.extend_from_slice(chunk);
    let mut lines = Vec::new();
    while let Some(pos) = buffer.iter().position(|&b| b == b'\n') {
        let line_bytes: Vec<u8> = buffer.drain(..=pos).collect();
        let trimmed = String::from_utf8_lossy(&line_bytes[..pos]).trim().to_string();
        if !trimmed.is_empty() {
            lines.push(trimmed);
        }
    }
    if buffer.len() > MAX_STDOUT_BUFFER_BYTES {
        buffer.clear();
        buffer.shrink_to_fit();
    }
    lines
}

async fn terminate_child_tree(
    child: &mut Child,
    child_pid: Option<i32>,
    force: bool,
    state: &Arc<Mutex<SharedState>>,
) -> i32 {
    #[cfg(unix)]
    {
        let _ = state;
        if let Some(pid) = child_pid.filter(|&p| p > 1) {
            let descendants = collect_unix_descendants(pid);
            if !force {
                // Graceful phase: SIGTERM descendants bottom-up, then process group.
                for d in &descendants {
                    // SAFETY: Sending SIGTERM to child descendant PIDs.
                    unsafe {
                        libc::kill(*d, libc::SIGTERM);
                    }
                }
                // SAFETY: Sending SIGTERM to the child's process group created via setsid().
                unsafe {
                    libc::kill(-pid, libc::SIGTERM);
                    libc::kill(pid, libc::SIGTERM);
                }
                if let Ok(Ok(status)) =
                    tokio::time::timeout(Duration::from_secs(2), child.wait()).await
                {
                    // Clean up any surviving separate-pgid descendants.
                    for d in collect_unix_descendants(pid) {
                        unsafe {
                            libc::kill(d, libc::SIGKILL);
                        }
                    }
                    return status.code().unwrap_or(-1);
                }
            }

            // Force phase: SIGKILL remaining descendants + process group + direct pid, then reap.
            for d in collect_unix_descendants(pid) {
                unsafe {
                    libc::kill(d, libc::SIGKILL);
                }
            }
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
                libc::kill(pid, libc::SIGKILL);
            }
        }
        let _ = child.kill().await;
        match tokio::time::timeout(Duration::from_secs(2), child.wait()).await {
            Ok(Ok(status)) => status.code().unwrap_or(-1),
            _ => -1,
        }
    }

    #[cfg(target_os = "windows")]
    {
        let _ = child_pid;
        if !force {
            // Stdin was already closed; allow brief graceful exit before terminating Job Object.
            if let Ok(Ok(status)) =
                tokio::time::timeout(Duration::from_millis(800), child.wait()).await
            {
                return status.code().unwrap_or(-1);
            }
        }
        {
            let s = state.lock().unwrap();
            if let Some(job) = s.job.as_ref() {
                job.terminate();
            }
        }
        let _ = child.kill().await;
        match tokio::time::timeout(Duration::from_secs(2), child.wait()).await {
            Ok(Ok(status)) => status.code().unwrap_or(-1),
            _ => -1,
        }
    }
}

#[cfg(unix)]
fn collect_unix_descendants(root_pid: i32) -> Vec<i32> {
    let table = crate::detection::ProcessTreeResolver::capture_table();
    crate::detection::ProcessTreeResolver::descendants(root_pid, &table)
        .into_iter()
        .map(|n| n.pid)
        .collect()
}
