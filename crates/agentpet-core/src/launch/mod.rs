use crate::models::{AgentModelCatalog, AgentPermissionMode};
use crate::transport::resolve_executable;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentLaunchRequest {
    pub provider_id: String,
    pub directory_path: String,
    pub model: Option<String>,
    pub resume_session_id: Option<String>,
    pub permission_mode: AgentPermissionMode,
}

impl AgentLaunchRequest {
    pub fn new(
        provider_id: impl Into<String>,
        directory_path: impl Into<String>,
        model: Option<String>,
        resume_session_id: Option<String>,
        permission_mode: AgentPermissionMode,
    ) -> Self {
        Self {
            provider_id: provider_id.into(),
            directory_path: directory_path.into(),
            model: model
                .map(|m| m.trim().to_string())
                .filter(|m| !m.is_empty()),
            resume_session_id: resume_session_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            permission_mode,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentLaunchResult {
    pub success: bool,
    pub error_message: Option<String>,
}

/// Cross-platform external terminal launcher (macOS `Terminal.app` via AppleScript,
/// Windows `wt.exe` with `powershell.exe` fallback) for first-time OAuth `/login` or `/mcp`.
pub struct AgentLauncher;

impl AgentLauncher {
    pub fn is_command_available(command: &str) -> bool {
        resolve_executable(command).is_some()
    }

    pub fn permission_mode_arguments(provider_id: &str, mode: AgentPermissionMode) -> Vec<String> {
        if mode == AgentPermissionMode::Ask {
            return Vec::new();
        }
        match provider_id.to_lowercase().as_str() {
            "claude" => match mode {
                AgentPermissionMode::Ask => Vec::new(),
                AgentPermissionMode::AcceptEdits => {
                    vec!["--permission-mode".to_string(), "acceptEdits".to_string()]
                }
                AgentPermissionMode::Auto => {
                    vec!["--permission-mode".to_string(), "auto".to_string()]
                }
                AgentPermissionMode::BypassAll => vec![
                    "--permission-mode".to_string(),
                    "bypassPermissions".to_string(),
                ],
            },
            "codex" => match mode {
                AgentPermissionMode::Ask | AgentPermissionMode::Auto => Vec::new(),
                AgentPermissionMode::AcceptEdits => vec![
                    "--sandbox".to_string(),
                    "workspace-write".to_string(),
                    "--ask-for-approval".to_string(),
                    "on-request".to_string(),
                ],
                AgentPermissionMode::BypassAll => {
                    vec!["--dangerously-bypass-approvals-and-sandbox".to_string()]
                }
            },
            _ => Vec::new(),
        }
    }

    pub fn build_terminal_launch_arguments(
        provider_id: &str,
        model: Option<&str>,
        resume_session_id: Option<&str>,
        permission_mode: AgentPermissionMode,
    ) -> Vec<String> {
        let mut args = Self::permission_mode_arguments(provider_id, permission_mode);
        if let Some(resume_id) = resume_session_id.map(str::trim).filter(|s| !s.is_empty()) {
            args.extend(AgentModelCatalog::interactive_resume_launch_arguments(
                provider_id,
                Some(resume_id),
                model,
            ));
        } else {
            args.extend(AgentModelCatalog::launch_arguments(provider_id, model));
        }
        args
    }

    pub fn shell_single_quoted(value: &str) -> String {
        format!("'{}'", value.replace('\'', "'\\''"))
    }

    pub fn launch(request: &AgentLaunchRequest) -> AgentLaunchResult {
        if request.directory_path.is_empty() || !Path::new(&request.directory_path).is_dir() {
            return AgentLaunchResult {
                success: false,
                error_message: Some("所選資料夾不存在或無法存取。".to_string()),
            };
        }
        let command_name = request.provider_id.to_lowercase();
        let Some(cli_path) = resolve_executable(&command_name) else {
            return AgentLaunchResult {
                success: false,
                error_message: Some(format!(
                    "這台電腦尚未安裝 `{command_name}`，請先安裝後再啟動。"
                )),
            };
        };

        let cli_args = Self::build_terminal_launch_arguments(
            &command_name,
            request.model.as_deref(),
            request.resume_session_id.as_deref(),
            request.permission_mode,
        );

        launch_in_external_terminal(&cli_path, &cli_args, &request.directory_path)
    }
}

#[cfg(target_os = "macos")]
fn launch_in_external_terminal(
    cli_path: &Path,
    cli_args: &[String],
    directory_path: &str,
) -> AgentLaunchResult {
    let mut parts = vec![cli_path.to_string_lossy().into_owned()];
    parts.extend(cli_args.iter().cloned());
    let full_cmd = parts
        .iter()
        .map(|s| AgentLauncher::shell_single_quoted(s))
        .collect::<Vec<_>>()
        .join(" ");
    let shell_cmd = format!(
        "cd {} && {}",
        AgentLauncher::shell_single_quoted(directory_path),
        full_cmd
    );
    let script = r#"on run argv
    tell application "Terminal"
        activate
        do script (item 1 of argv)
    end tell
end run"#;
    match std::process::Command::new("/usr/bin/osascript")
        .args(["-e", script, "--", &shell_cmd])
        .output()
    {
        Ok(out) if out.status.success() => AgentLaunchResult {
            success: true,
            error_message: None,
        },
        Ok(out) => AgentLaunchResult {
            success: false,
            error_message: Some(String::from_utf8_lossy(&out.stderr).trim().to_string()),
        },
        Err(e) => AgentLaunchResult {
            success: false,
            error_message: Some(format!("啟動 Terminal.app 失敗：{e}")),
        },
    }
}

#[cfg(target_os = "windows")]
fn launch_in_external_terminal(
    cli_path: &Path,
    cli_args: &[String],
    directory_path: &str,
) -> AgentLaunchResult {
    let cli_str = cli_path.to_string_lossy().into_owned();
    if let Some(wt_path) = resolve_executable("wt.exe") {
        let mut args = vec!["-d".to_string(), directory_path.to_string(), "--".to_string(), cli_str.clone()];
        args.extend(cli_args.iter().cloned());
        match std::process::Command::new(wt_path).args(&args).spawn() {
            Ok(_) => {
                return AgentLaunchResult {
                    success: true,
                    error_message: None,
                };
            }
            Err(_) => {
                // Fall through to powershell.exe fallback below.
            }
        }
    }

    let ps_quote = |s: &str| format!("'{}'", s.replace('\'', "''"));
    let args_ps = cli_args
        .iter()
        .map(|a| ps_quote(a))
        .collect::<Vec<_>>()
        .join(" ");
    let command = if args_ps.is_empty() {
        format!(
            "Set-Location -LiteralPath {}; & {}",
            ps_quote(directory_path),
            ps_quote(&cli_str)
        )
    } else {
        format!(
            "Set-Location -LiteralPath {}; & {} {}",
            ps_quote(directory_path),
            ps_quote(&cli_str),
            args_ps
        )
    };

    match std::process::Command::new("powershell.exe")
        .args(["-NoExit", "-Command", &command])
        .spawn()
    {
        Ok(_) => AgentLaunchResult {
            success: true,
            error_message: None,
        },
        Err(e) => AgentLaunchResult {
            success: false,
            error_message: Some(format!("啟動外部終端失敗：{e}")),
        },
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn launch_in_external_terminal(
    cli_path: &Path,
    cli_args: &[String],
    directory_path: &str,
) -> AgentLaunchResult {
    let _ = (cli_path, cli_args, directory_path);
    AgentLaunchResult {
        success: false,
        error_message: Some("目前平台僅於 macOS（Terminal.app）與 Windows（wt.exe / powershell.exe）支援外部終端啟動。".to_string()),
    }
}
