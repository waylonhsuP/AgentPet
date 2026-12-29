use agentpet_core::chat::{ChatTranscriptReader, SessionCatalogRoots, SessionHistoryCatalog};
use agentpet_core::detection::{
    AgyAgentProvider, ClaudeAgentProvider, CodexAgentProvider, CwdResolver, ProcessScanner,
    ProcessTreeResolver,
};
use agentpet_core::launch::{AgentLaunchRequest, AgentLauncher};
use agentpet_core::models::{
    AgentModelCatalog, AgentPermissionMode, ChatRole, ProcessEntry, ProcessTreeNode,
    SlashCommandDecision, SlashCommandGuard,
};
use chrono::{Duration, Utc};
use std::collections::{HashMap, HashSet};

#[test]
fn process_scanner_and_elapsed_time_parsing() {
    assert_eq!(ProcessScanner::parse_elapsed_seconds("00:42"), Some(42.0));
    assert_eq!(
        ProcessScanner::parse_elapsed_seconds("01:02:03"),
        Some(3723.0)
    );
    assert_eq!(
        ProcessScanner::parse_elapsed_seconds("2-03:04:05"),
        Some(2.0 * 86_400.0 + 3.0 * 3600.0 + 4.0 * 60.0 + 5.0)
    );
    assert_eq!(ProcessScanner::parse_elapsed_seconds("claude"), None);

    let now = Utc::now();
    let sample = "\
  PID ELAPSED COMM       ARGS
  101 00:05   claude     claude --model sonnet
  202 01:00   codex      codex -m gpt-5.4
";
    let entries = ProcessScanner::parse_ps_output(sample, now);
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].pid, 101);
    assert_eq!(entries[0].comm_basename(), "claude");
    assert!(entries[0].started_at.is_some());
    assert_eq!(entries[1].pid, 202);
    assert_eq!(entries[1].args, "codex -m gpt-5.4");
}

#[test]
fn process_tree_descendants_bottom_up_cycle_safe_and_host_resolution() {
    let sample = "\
  PID  PPID COMM       ARGS
  500     1 iTerm2     /Applications/iTerm.app/Contents/MacOS/iTerm2
  510   500 zsh        -zsh
  520   510 claude     claude
  600     1 Terminal   /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal
  610   600 tmux       tmux attach
  700     1 tmux       tmux new-session -d
  710   700 zsh        -zsh
  720   710 codex      codex
  800   520 zsh        zsh -c sleep 117
  810   800 sleep      sleep 117
";
    let table = ProcessTreeResolver::parse(sample);
    let gui_pids: HashSet<i32> = [500, 600].into_iter().collect();

    assert_eq!(
        ProcessTreeResolver::find_host_app_pid(520, &gui_pids, &table),
        Some(500)
    );
    assert_eq!(
        ProcessTreeResolver::find_host_app_pid(720, &gui_pids, &table),
        Some(600)
    );

    let desc: Vec<i32> = ProcessTreeResolver::descendants(520, &table)
        .into_iter()
        .map(|n| n.pid)
        .collect();
    assert_eq!(desc, vec![810, 800]);

    // Cycle safety: 10 <-> 20 terminates cleanly.
    let mut cyclic = HashMap::new();
    cyclic.insert(
        10,
        ProcessTreeNode {
            pid: 10,
            ppid: 20,
            comm: "a".into(),
            args: "a".into(),
        },
    );
    cyclic.insert(
        20,
        ProcessTreeNode {
            pid: 20,
            ppid: 10,
            comm: "b".into(),
            args: "b".into(),
        },
    );
    let cyc_desc: Vec<i32> = ProcessTreeResolver::descendants(10, &cyclic)
        .into_iter()
        .map(|n| n.pid)
        .collect();
    assert_eq!(cyc_desc, vec![20]);
}

#[test]
fn cwd_resolver_and_subcommand_position_provider_exclusions() {
    let lsof = "p101\nf cwd\nn/Users/demo/Workspace/AgentPet\np202\nn/tmp/other\n";
    let map = CwdResolver::parse_lsof_output(lsof);
    assert_eq!(
        map.get(&101).map(String::as_str),
        Some("/Users/demo/Workspace/AgentPet")
    );
    assert_eq!(
        CwdResolver::project_label(Some("/Users/demo/Workspace/AgentPet"), 101),
        "AgentPet"
    );

    // Agy excludes `agy acp` in subcommand position, NOT when `acp` appears inside a prompt/flag value.
    let agy_acp = ProcessEntry {
        pid: 1,
        comm: "agy".into(),
        args: "agy --model pro acp".into(),
        started_at: None,
    };
    let agy_normal_with_acp_arg = ProcessEntry {
        pid: 2,
        comm: "agy".into(),
        args: "agy -p fix_acp_bug".into(),
        started_at: None,
    };
    assert!(!AgyAgentProvider::matches(&agy_acp));
    assert!(AgyAgentProvider::matches(&agy_normal_with_acp_arg));

    // Codex excludes `codex app-server` in subcommand position only.
    let codex_srv = ProcessEntry {
        pid: 3,
        comm: "codex".into(),
        args: "codex -m gpt-5.4 app-server".into(),
        started_at: None,
    };
    let codex_cli = ProcessEntry {
        pid: 4,
        comm: "codex".into(),
        args: "codex -m gpt-5.4".into(),
        started_at: None,
    };
    assert!(!CodexAgentProvider::matches(&codex_srv));
    assert!(CodexAgentProvider::matches(&codex_cli));
}

#[test]
fn windows_backslash_path_provider_matching() {
    let win_claude_node = ProcessEntry {
        pid: 10,
        comm: "node.exe".into(),
        args: r"C:\Program Files\nodejs\node.exe C:\Users\dev\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js".into(),
        started_at: None,
    };
    let win_claude_bin_dir = ProcessEntry {
        pid: 11,
        comm: "node.exe".into(),
        args: r"node.exe C:\Users\dev\AppData\Roaming\npm\claude".into(),
        started_at: None,
    };
    let win_claude_managed = ProcessEntry {
        pid: 12,
        comm: "node.exe".into(),
        args: r"node.exe C:\Users\dev\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js -p --output-format stream-json".into(),
        started_at: None,
    };
    assert!(ClaudeAgentProvider::matches(&win_claude_node));
    assert!(ClaudeAgentProvider::matches(&win_claude_bin_dir));
    assert!(!ClaudeAgentProvider::matches(&win_claude_managed));

    let win_codex_node = ProcessEntry {
        pid: 13,
        comm: "node.exe".into(),
        args: r"node.exe C:\Users\dev\AppData\Roaming\npm\node_modules\@openai\codex\bin\codex.js".into(),
        started_at: None,
    };
    let win_codex_bin = ProcessEntry {
        pid: 14,
        comm: "node.exe".into(),
        args: r"node.exe C:\Users\dev\AppData\Roaming\npm\codex".into(),
        started_at: None,
    };
    let win_codex_app_server = ProcessEntry {
        pid: 15,
        comm: "codex.exe".into(),
        args: r"C:\Users\dev\AppData\Roaming\npm\codex.exe app-server".into(),
        started_at: None,
    };
    assert!(CodexAgentProvider::matches(&win_codex_node));
    assert!(CodexAgentProvider::matches(&win_codex_bin));
    assert!(!CodexAgentProvider::matches(&win_codex_app_server));

    let win_agy_node = ProcessEntry {
        pid: 16,
        comm: "node.exe".into(),
        args: r"node.exe C:\Users\dev\AppData\Roaming\npm\agy\cli.js".into(),
        started_at: None,
    };
    let win_agy_acp = ProcessEntry {
        pid: 17,
        comm: "agy.exe".into(),
        args: r"C:\Users\dev\AppData\Roaming\npm\agy.exe acp".into(),
        started_at: None,
    };
    assert!(AgyAgentProvider::matches(&win_agy_node));
    assert!(!AgyAgentProvider::matches(&win_agy_acp));
}

#[test]
fn claude_same_repo_session_isolation_by_session_id() {
    let dir = tempfile::tempdir().unwrap();
    let cwd = "/Users/demo/Workspace/AgentPet";
    let project_dir = dir.path().join(ClaudeAgentProvider::encode_project_path(cwd));
    std::fs::create_dir_all(&project_dir).unwrap();

    let manager_uuid = "11111111-1111-4111-8111-111111111111";
    let worker_uuid = "22222222-2222-4222-8222-222222222222";

    assert_eq!(
        ClaudeAgentProvider::explicit_session_id(&format!("claude --session-id={worker_uuid}")),
        Some(worker_uuid.to_string())
    );
    assert_eq!(
        ClaudeAgentProvider::explicit_bound_session_id(&format!(
            "claude --model sonnet --session-id {worker_uuid}"
        )),
        Some(worker_uuid.to_string())
    );

    let manager_log = project_dir.join(format!("{manager_uuid}.jsonl"));
    std::fs::write(
        &manager_log,
        r#"{"type":"user","sessionId":"11111111-1111-4111-8111-111111111111","message":{"role":"user","content":"Manager prompt"}}"#,
    )
    .unwrap();

    let provider = ClaudeAgentProvider::with_projects_root(dir.path().to_path_buf());

    // Before worker JSONL exists, explicit `--session-id` MUST return None (never steal manager's JSONL).
    assert!(provider
        .locate_latest_project_log(
            Some(cwd),
            Some(Utc::now() - Duration::seconds(2)),
            &format!("claude --session-id {worker_uuid}")
        )
        .is_none());

    // Once worker JSONL exists, `--session-id` resolves the exact worker JSONL.
    let worker_log = project_dir.join(format!("{worker_uuid}.jsonl"));
    std::fs::write(
        &worker_log,
        r#"{"type":"assistant","sessionId":"22222222-2222-4222-8222-222222222222","message":{"role":"assistant","content":"WORKER-ONLY-OK"}}"#,
    )
    .unwrap();

    let matched = provider
        .locate_latest_project_log(
            Some(cwd),
            Some(Utc::now() - Duration::seconds(2)),
            &format!("claude --session-id {worker_uuid}"),
        )
        .unwrap();
    assert_eq!(matched, worker_log);
}

#[test]
fn transcript_reader_session_catalog_model_catalog_slash_guard_and_launcher() {
    let claude_lines = vec![
        r#"{"type":"user","sessionId":"sess-abc","uuid":"u1","message":{"role":"user","content":"幫我跑測試"}}"#.to_string(),
        r#"{"type":"assistant","sessionId":"sess-abc","uuid":"a1","message":{"id":"m1","role":"assistant","model":"claude-sonnet-4-20250514","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"cargo test"}},{"type":"text","text":"全部通過！"}]}}"#.to_string(),
    ];
    let (sid, msgs, model) =
        ChatTranscriptReader::parse_claude_transcript(&claude_lines, None, 20);
    assert_eq!(sid.as_deref(), Some("sess-abc"));
    assert_eq!(model.as_deref(), Some("claude-sonnet-4-20250514"));
    assert_eq!(msgs.len(), 3);
    assert_eq!(msgs[0].role, ChatRole::User);
    assert_eq!(msgs[1].role, ChatRole::Tool);
    assert_eq!(msgs[1].text, "Bash: cargo test");
    assert_eq!(msgs[2].role, ChatRole::Assistant);
    assert_eq!(
        AgentModelCatalog::short_display_name(model.as_deref()),
        Some("sonnet-4".to_string())
    );

    // Codex transcript parsing
    let codex_lines = vec![
        r#"{"type":"session_meta","payload":{"id":"codex-777","model":"gpt-5.4","cwd":"/repo"}}"#.to_string(),
        r#"{"type":"event_msg","payload":{"type":"user_message","message":"跑測試"}}"#.to_string(),
        r#"{"type":"event_msg","payload":{"type":"agent_message","message":"完成"}}"#.to_string(),
    ];
    let (csid, cmsgs, cmodel) = ChatTranscriptReader::parse_codex_transcript(&codex_lines, None, 20);
    assert_eq!(csid.as_deref(), Some("codex-777"));
    assert_eq!(cmodel.as_deref(), Some("gpt-5.4"));
    assert_eq!(cmsgs.len(), 2);

    // SlashCommandGuard
    assert_eq!(
        SlashCommandGuard::evaluate("/usage"),
        SlashCommandDecision::BlockInteractiveTui {
            command: "/usage".into()
        }
    );
    assert_eq!(SlashCommandGuard::evaluate("/skill"), SlashCommandDecision::Allow);
    assert_eq!(
        SlashCommandGuard::evaluate("/resume abc-123"),
        SlashCommandDecision::RouteToSessionResume {
            session_id: Some("abc-123".into())
        }
    );
    assert_eq!(
        SlashCommandGuard::evaluate("/model opus"),
        SlashCommandDecision::RouteToModelSwitch {
            model: Some("opus".into())
        }
    );

    // AgentLauncher args & quoting
    assert_eq!(
        AgentLauncher::build_terminal_launch_arguments(
            "codex",
            Some("gpt-5.4"),
            Some("codex-99"),
            AgentPermissionMode::AcceptEdits
        ),
        vec![
            "--sandbox",
            "workspace-write",
            "--ask-for-approval",
            "on-request",
            "-m",
            "gpt-5.4",
            "resume",
            "codex-99"
        ]
    );
    assert_eq!(
        AgentLauncher::shell_single_quoted("/Users/o'neil/my repo"),
        "'/Users/o'\\''neil/my repo'"
    );
    let req = AgentLaunchRequest::new(
        "claude",
        "/nonexistent/path/that/does/not/exist",
        None,
        None,
        AgentPermissionMode::Ask,
    );
    assert!(!AgentLauncher::launch(&req).success);

    // SessionHistoryCatalog discovery
    let dir = tempfile::tempdir().unwrap();
    let cwd = "/Users/demo/Repo";
    let claude_root = dir.path().join("claude");
    let proj_dir = claude_root.join(ClaudeAgentProvider::encode_project_path(cwd));
    std::fs::create_dir_all(&proj_dir).unwrap();
    std::fs::write(
        proj_dir.join("sess-1.jsonl"),
        claude_lines.join("\n"),
    )
    .unwrap();

    let roots = SessionCatalogRoots {
        claude_projects_root: claude_root,
        codex_sessions_root: dir.path().join("codex"),
        agy_brain_root: dir.path().join("agy"),
    };
    let listed = SessionHistoryCatalog::list_sessions(
        "claude",
        cwd,
        10,
        Some("sess-abc"),
        &HashSet::new(),
        &roots,
    );
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].id, "sess-abc");
    assert!(listed[0].is_current_session);
}
