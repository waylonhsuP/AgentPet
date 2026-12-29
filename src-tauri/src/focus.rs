use agentpet_core::models::AgentInstance;
use std::path::Path;

/// Focuses the host terminal/IDE window for an external agent, or opens the project
/// folder in an installed IDE for a structured worker.
pub fn focus_agent(agent: &AgentInstance, is_structured: bool) -> Result<(), String> {
    if is_structured {
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd);
        }
        return Err("此結構化 Worker 沒有關聯的工作目錄。".to_string());
    }

    #[cfg(target_os = "macos")]
    {
        if focus_macos_host_pid(agent.pid) {
            return Ok(());
        }
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd);
        }
        Err(format!("找不到 PID {} 所屬的終端視窗。", agent.pid))
    }

    #[cfg(target_os = "windows")]
    {
        if focus_windows_host_pid(agent.pid) {
            return Ok(());
        }
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd);
        }
        Err(format!("找不到 PID {} 所屬的 Windows 終端或 IDE 視窗。", agent.pid))
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd);
        }
        Err("目前平台不支援視窗跳轉。".to_string())
    }
}

/// Opens a project directory in the first detected local IDE (Antigravity / Cursor / VS Code / Windsurf / Zed),
/// falling back to the OS file manager if no IDE is installed.
pub fn open_project_in_ide(cwd: &str) -> Result<(), String> {
    let trimmed = cwd.trim();
    if trimmed.is_empty() || !Path::new(trimmed).exists() {
        return Err(format!("資料夾不存在或無法存取：{trimmed}"));
    }

    #[cfg(target_os = "macos")]
    {
        let candidates = [
            ("/Applications/Antigravity.app", "Antigravity"),
            ("/Applications/Cursor.app", "Cursor"),
            ("/Applications/Visual Studio Code.app", "Visual Studio Code"),
            ("/Applications/Windsurf.app", "Windsurf"),
            ("/Applications/Zed.app", "Zed"),
        ];
        for (app_path, app_name) in candidates {
            if Path::new(app_path).exists() {
                if std::process::Command::new("/usr/bin/open")
                    .args(["-a", app_name, trimmed])
                    .spawn()
                    .is_ok()
                {
                    return Ok(());
                }
            }
        }
        std::process::Command::new("/usr/bin/open")
            .arg(trimmed)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法開啟專案資料夾：{e}"))
    }

    #[cfg(target_os = "windows")]
    {
        use agentpet_core::transport::resolve_executable;
        use std::os::windows::process::CommandExt;
        use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

        for cli in ["antigravity", "cursor", "code", "windsurf"] {
            if let Some(exe) = resolve_executable(cli) {
                let mut cmd = std::process::Command::new(exe);
                cmd.arg(trimmed).creation_flags(CREATE_NO_WINDOW);
                if cmd.spawn().is_ok() {
                    return Ok(());
                }
            }
        }
        std::process::Command::new("explorer.exe")
            .arg(trimmed)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法開啟專案資料夾：{e}"))
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        use agentpet_core::transport::resolve_executable;
        for cli in ["cursor", "code", "windsurf"] {
            if let Some(exe) = resolve_executable(cli) {
                if std::process::Command::new(exe).arg(trimmed).spawn().is_ok() {
                    return Ok(());
                }
            }
        }
        std::process::Command::new("xdg-open")
            .arg(trimmed)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法開啟專案資料夾：{e}"))
    }
}

#[cfg(target_os = "macos")]
fn focus_macos_host_pid(agent_pid: i32) -> bool {
    use agentpet_core::detection::ProcessTreeResolver;
    use std::collections::HashSet;

    let table = ProcessTreeResolver::capture_table();
    // Collect GUI app bundle PIDs from the process table (`.app/Contents/MacOS/`).
    let gui_pids: HashSet<i32> = table
        .values()
        .filter(|n| n.args.contains(".app/Contents/MacOS/") || n.comm.contains(".app/Contents/MacOS/"))
        .map(|n| n.pid)
        .collect();

    let Some(host_pid) = ProcessTreeResolver::find_host_app_pid(agent_pid, &gui_pids, &table) else {
        return false;
    };

    let script = format!(
        "tell application \"System Events\" to set frontmost of first process whose unix id is {host_pid} to true"
    );
    std::process::Command::new("/usr/bin/osascript")
        .args(["-e", &script])
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

#[cfg(target_os = "windows")]
fn focus_windows_host_pid(agent_pid: i32) -> bool {
    use agentpet_core::detection::ProcessTreeResolver;
    use windows_sys::Win32::Foundation::{BOOL, HWND, LPARAM};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        EnumWindows, GetWindowThreadProcessId, IsIconic, IsWindowVisible, SetForegroundWindow,
        ShowWindow, SW_RESTORE,
    };

    let table = ProcessTreeResolver::capture_table();
    let mut candidate_pids = vec![agent_pid as u32];
    for anc in ProcessTreeResolver::ancestors(agent_pid, &table) {
        if anc.pid > 0 {
            candidate_pids.push(anc.pid as u32);
        }
    }

    struct SearchCtx {
        candidates: Vec<u32>,
        best_rank: usize,
        best_hwnd: HWND,
    }

    unsafe extern "system" fn enum_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
        if IsWindowVisible(hwnd) == 0 {
            return 1;
        }
        let ctx = &mut *(lparam as *mut SearchCtx);
        let mut win_pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut win_pid);
        if let Some(rank) = ctx.candidates.iter().position(|&p| p == win_pid) {
            if rank < ctx.best_rank {
                ctx.best_rank = rank;
                ctx.best_hwnd = hwnd;
            }
        }
        1
    }

    let mut ctx = SearchCtx {
        candidates: candidate_pids,
        best_rank: usize::MAX,
        best_hwnd: std::ptr::null_mut(),
    };

    unsafe {
        EnumWindows(Some(enum_proc), (&mut ctx as *mut SearchCtx) as LPARAM);
        if !ctx.best_hwnd.is_null() {
            if IsIconic(ctx.best_hwnd) != 0 {
                ShowWindow(ctx.best_hwnd, SW_RESTORE);
            }
            SetForegroundWindow(ctx.best_hwnd);
            return true;
        }
    }
    false
}
