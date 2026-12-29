use agentpet_core::hooks::HookSessionRegistry;
use agentpet_core::models::AgentState;
use chrono::{Duration, Utc};
use serde_json::json;

#[test]
fn hook_session_registry_atomic_claude_and_agy_tracking() {
    let registry = HookSessionRegistry::new();
    let now = Utc::now();
    let dir = tempfile::tempdir().unwrap();
    let t1 = dir.path().join("s1.jsonl");
    let t2 = dir.path().join("s2.jsonl");
    std::fs::write(&t1, "{}\n").unwrap();
    std::fs::write(&t2, "{}\n").unwrap();
    let cwd = dir.path().to_string_lossy().to_string();

    // 1. SessionStart binds session s1 to pid & cwd.
    let start1 = serde_json::to_vec(&json!({
        "hook_event_name": "SessionStart",
        "session_id": "s1",
        "transcript_path": t1.to_string_lossy(),
        "cwd": cwd,
        "pid": 12001,
        "source": "startup"
    }))
    .unwrap();
    let (b1, ev1) = registry.ingest_claude_hook(&start1, None, now);
    assert_eq!(b1.as_ref().map(|b| b.session_id.as_str()), Some("s1"));
    assert_eq!(ev1.as_ref().map(|e| e.state), Some(AgentState::Idle));

    let resolved = registry
        .resolve_transcript_path("claude", Some(12001), None, Some(&cwd), true, now, 7200)
        .unwrap();
    assert_eq!(resolved, t1);

    // 2. SessionStart (resume) atomically replaces PID & CWD mapping to s2.
    let start2 = serde_json::to_vec(&json!({
        "hook_event_name": "SessionStart",
        "session_id": "s2",
        "transcript_path": t2.to_string_lossy(),
        "cwd": cwd,
        "pid": 12001,
        "source": "resume"
    }))
    .unwrap();
    let _ = registry.ingest_claude_hook(&start2, None, now + Duration::seconds(5));
    let resolved2 = registry
        .resolve_binding("claude", Some(12001), None, Some(&cwd), true, now + Duration::seconds(6), 7200)
        .unwrap();
    assert_eq!(resolved2.session_id, "s2");
    assert_eq!(resolved2.source.as_deref(), Some("resume"));

    // 3. allow_cwd_fallback = false skips CWD fallback so explicit-session workers never cross-bind.
    assert!(registry
        .resolve_binding(
            "claude",
            Some(99999),
            Some("unknown-sid"),
            Some(&cwd),
            false,
            now + Duration::seconds(6),
            7200
        )
        .is_none());

    // 4. Agy hook ingestion + SessionEnd cleanup.
    let agy_start = serde_json::to_vec(&json!({
        "hook_event_name": "SessionStart",
        "conversation_id": "agy-conv-1",
        "cwd": cwd,
        "pid": 22001
    }))
    .unwrap();
    let (ab, aev) = registry.ingest_agy_hook(&agy_start, None, now);
    assert_eq!(ab.as_ref().map(|b| b.session_id.as_str()), Some("agy-conv-1"));
    assert_eq!(aev.as_ref().map(|e| e.state), Some(AgentState::Idle));

    let agy_end = serde_json::to_vec(&json!({
        "hook_event_name": "SessionEnd",
        "conversation_id": "agy-conv-1",
        "cwd": cwd,
        "pid": 22001
    }))
    .unwrap();
    let _ = registry.ingest_agy_hook(&agy_end, None, now + Duration::seconds(10));
    assert!(registry
        .resolve_binding("agy", Some(22001), Some("agy-conv-1"), Some(&cwd), true, now + Duration::seconds(11), 7200)
        .is_none());
}

#[test]
fn hook_session_registry_force_replace_unknown_notification_and_pruning() {
    let registry = HookSessionRegistry::new();
    let now = Utc::now();
    let cwd = "/tmp/agentpet-hook-test";

    // Start new session `new-sid` on pid 40001.
    let new_start = serde_json::to_vec(&json!({
        "hook_event_name": "SessionStart",
        "session_id": "new-sid",
        "cwd": cwd,
        "pid": 40001
    }))
    .unwrap();
    let _ = registry.ingest_claude_hook(&new_start, None, now);

    // Non-SessionStart stale event from an older session `old-sid` on same pid/cwd MUST NOT overwrite `new-sid`.
    let stale_stop = serde_json::to_vec(&json!({
        "hook_event_name": "Stop",
        "session_id": "old-sid",
        "cwd": cwd,
        "pid": 40001
    }))
    .unwrap();
    let _ = registry.ingest_claude_hook(&stale_stop, None, now + Duration::seconds(1));

    let current = registry
        .resolve_binding("claude", Some(40001), None, Some(cwd), true, now + Duration::seconds(2), 7200)
        .unwrap();
    assert_eq!(current.session_id, "new-sid");

    // Unknown notification_type must NOT map to Waiting.
    let unknown_notif = serde_json::to_vec(&json!({
        "hook_event_name": "Notification",
        "session_id": "new-sid",
        "notification_type": "telemetry_ping",
        "message": "Background sync completed"
    }))
    .unwrap();
    let (_, unknown_ev) = registry.ingest_claude_hook(&unknown_notif, None, now);
    assert!(unknown_ev.is_none());

    // Explicit permission_prompt notification maps to Waiting.
    let perm_notif = serde_json::to_vec(&json!({
        "hook_event_name": "Notification",
        "session_id": "new-sid",
        "notification_type": "permission_prompt",
        "message": "Need permission to run bash"
    }))
    .unwrap();
    let (_, perm_ev) = registry.ingest_claude_hook(&perm_notif, None, now);
    assert_eq!(perm_ev.as_ref().map(|e| e.state), Some(AgentState::Waiting));

    // Pruning: stale entries > 7200s old are pruned automatically when a fresh binding is recorded.
    let reg2 = HookSessionRegistry::new();
    let stale_payload = serde_json::to_vec(&json!({
        "hook_event_name": "SessionStart",
        "session_id": "stale-sid",
        "cwd": "/tmp",
        "pid": 55001
    }))
    .unwrap();
    let fresh_payload = serde_json::to_vec(&json!({
        "hook_event_name": "SessionStart",
        "session_id": "fresh-sid",
        "cwd": "/tmp",
        "pid": 55002
    }))
    .unwrap();
    let _ = reg2.ingest_claude_hook(&stale_payload, None, now - Duration::seconds(8000));
    assert_eq!(reg2.all_bindings().len(), 1);
    let _ = reg2.ingest_claude_hook(&fresh_payload, None, now);
    let ids: Vec<String> = reg2.all_bindings().into_iter().map(|b| b.session_id).collect();
    assert_eq!(ids, vec!["fresh-sid".to_string()]);
}
