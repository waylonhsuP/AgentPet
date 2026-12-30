use agentpet_core::models::AgentInstance;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstalledIde {
    pub name: String,
    pub path: String,
}

/// Detects locally installed IDEs in priority order (Antigravity, Cursor, VS Code, Windsurf, Zed).
/// - macOS: scans `/Applications` and `~/Applications`
/// - Windows: checks both `PATH` (via `resolve_executable`) and `%LOCALAPPDATA%\Programs\`
/// - Linux: checks `PATH`
pub fn detect_installed_ides() -> Vec<InstalledIde> {
    #[cfg(target_os = "macos")]
    {
        let home_apps = agentpet_core::models::user_home_dir().join("Applications");
        let roots = [std::path::PathBuf::from("/Applications"), home_apps];
        let defs = [
            ("Antigravity", "Antigravity.app"),
            ("Cursor", "Cursor.app"),
            ("Visual Studio Code", "Visual Studio Code.app"),
            ("Windsurf", "Windsurf.app"),
            ("Zed", "Zed.app"),
        ];
        let mut found = Vec::new();
        for (name, bundle) in defs {
            for root in &roots {
                let candidate = root.join(bundle);
                if candidate.exists() {
                    found.push(InstalledIde {
                        name: name.to_string(),
                        path: candidate.to_string_lossy().into_owned(),
                    });
                    break;
                }
            }
        }
        found
    }

    #[cfg(target_os = "windows")]
    {
        use agentpet_core::transport::resolve_executable;

        let local_app_data = std::env::var_os("LOCALAPPDATA");
        let defs: &[(&str, &[&str], &[&str])] = &[
            (
                "Antigravity",
                &["antigravity", "agy"],
                &["Antigravity\\Antigravity.exe"],
            ),
            ("Cursor", &["cursor"], &["cursor\\Cursor.exe"]),
            (
                "Visual Studio Code",
                &["code"],
                &["Microsoft VS Code\\Code.exe"],
            ),
            ("Windsurf", &["windsurf"], &["Windsurf\\Windsurf.exe"]),
        ];

        let mut found = Vec::new();
        for (name, clis, rel_exes) in defs {
            let mut matched_path: Option<String> = None;
            for cli in *clis {
                if let Some(exe) = resolve_executable(cli) {
                    matched_path = Some(exe.to_string_lossy().into_owned());
                    break;
                }
            }
            if matched_path.is_none() {
                if let Some(ref base) = local_app_data {
                    let programs = std::path::PathBuf::from(base).join("Programs");
                    for rel in *rel_exes {
                        let candidate = programs.join(rel);
                        if candidate.is_file() {
                            matched_path = Some(candidate.to_string_lossy().into_owned());
                            break;
                        }
                    }
                }
            }
            if let Some(path) = matched_path {
                found.push(InstalledIde {
                    name: (*name).to_string(),
                    path,
                });
            }
        }
        found
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        use agentpet_core::transport::resolve_executable;

        let defs = [
            ("Antigravity", "antigravity"),
            ("Cursor", "cursor"),
            ("Visual Studio Code", "code"),
            ("Windsurf", "windsurf"),
            ("Zed", "zed"),
        ];
        let mut found = Vec::new();
        for (name, cli) in defs {
            if let Some(exe) = resolve_executable(cli) {
                found.push(InstalledIde {
                    name: name.to_string(),
                    path: exe.to_string_lossy().into_owned(),
                });
            }
        }
        found
    }
}

/// Focuses the host terminal/IDE window for an external agent, or opens the project
/// folder in an installed IDE for a structured worker.
pub fn focus_agent(
    agent: &AgentInstance,
    is_structured: bool,
    preferred_ide: Option<&str>,
) -> Result<(), String> {
    if is_structured {
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd, preferred_ide);
        }
        return Err("此結構化 Worker 沒有關聯的工作目錄。".to_string());
    }

    #[cfg(target_os = "macos")]
    {
        if focus_macos_host_pid(agent.pid) {
            return Ok(());
        }
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd, preferred_ide);
        }
        Err(format!("找不到 PID {} 所屬的終端視窗。", agent.pid))
    }

    #[cfg(target_os = "windows")]
    {
        if focus_windows_host_pid(agent.pid) {
            return Ok(());
        }
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd, preferred_ide);
        }
        Err(format!("找不到 PID {} 所屬的 Windows 終端或 IDE 視窗。", agent.pid))
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        if let Some(ref cwd) = agent.cwd {
            return open_project_in_ide(cwd, preferred_ide);
        }
        Err("目前平台不支援視窗跳轉。".to_string())
    }
}

/// Opens a project directory with a specific IDE bundle/executable path.
pub fn open_project_in_specific_ide(cwd: &str, ide_path: &str) -> Result<(), String> {
    let trimmed_cwd = cwd.trim();
    if trimmed_cwd.is_empty() || !Path::new(trimmed_cwd).exists() {
        return Err(format!("資料夾不存在或無法存取：{trimmed_cwd}"));
    }
    let trimmed_ide = ide_path.trim();
    if trimmed_ide.is_empty() {
        return Err("未指定有效的 IDE 路徑。".to_string());
    }

    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("/usr/bin/open")
            .args(["-a", trimmed_ide, trimmed_cwd])
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法使用指定 IDE 開啟專案：{e}"))
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

        std::process::Command::new(trimmed_ide)
            .arg(trimmed_cwd)
            .creation_flags(CREATE_NO_WINDOW)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法使用指定 IDE 開啟專案：{e}"))
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        std::process::Command::new(trimmed_ide)
            .arg(trimmed_cwd)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法使用指定 IDE 開啟專案：{e}"))
    }
}

/// Opens a project directory using the user's preferred IDE (if configured and available),
/// otherwise the first detected local IDE, falling back to the OS file manager.
pub fn open_project_in_ide(cwd: &str, preferred_ide: Option<&str>) -> Result<(), String> {
    let trimmed = cwd.trim();
    if trimmed.is_empty() || !Path::new(trimmed).exists() {
        return Err(format!("資料夾不存在或無法存取：{trimmed}"));
    }

    if let Some(pref) = preferred_ide.map(str::trim).filter(|s| !s.is_empty()) {
        if Path::new(pref).exists() && open_project_in_specific_ide(trimmed, pref).is_ok() {
            return Ok(());
        }
    }

    for ide in detect_installed_ides() {
        if open_project_in_specific_ide(trimmed, &ide.path).is_ok() {
            return Ok(());
        }
    }

    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("/usr/bin/open")
            .arg(trimmed)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法開啟專案資料夾：{e}"))
    }

    #[cfg(target_os = "windows")]
    {
        std::process::Command::new("explorer.exe")
            .arg(trimmed)
            .spawn()
            .map(|_| ())
            .map_err(|e| format!("無法開啟專案資料夾：{e}"))
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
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
