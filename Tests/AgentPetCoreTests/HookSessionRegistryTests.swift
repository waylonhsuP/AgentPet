import XCTest
import Foundation
@testable import AgentPetCore

final class HookSessionRegistryTests: XCTestCase {
    func testHookHTTPAndJSONParsing() {
        let rawHTTP = "POST /event HTTP/1.1\r\nHost: 127.0.0.1:17890\r\nContent-Length: 48\r\n\r\n{\"pid\":1234,\"state\":\"waiting\",\"detail\":\"需要確認\"}"
        let parsed = LocalHookServer.parseHTTPRequest(rawHTTP)
        XCTAssertEqual(parsed?.method, "POST")
        XCTAssertEqual(parsed?.path, "/event")

        let event = parsed.flatMap { LocalHookServer.decodeHookEvent(from: $0.body) }
        XCTAssertEqual(event?.pid, 1234)
        XCTAssertEqual(event?.state, .waiting)
        XCTAssertEqual(event?.detail, "需要確認")
    }

    func testHookSessionRegistryAtomicClaudeAndAgyTracking() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("agentpet-hooks-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let cwd = "/Users/demo/Workspace/AgentPet"
        let claudeProjects = tempRoot.appendingPathComponent("claude-projects", isDirectory: true)
        let projectDir = claudeProjects.appendingPathComponent(ClaudeAgentProvider.encodeProjectPath(cwd), isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let sessionA = "aaaa1111-1111-4111-8111-111111111111"
        let sessionB = "bbbb2222-2222-4222-8222-222222222222"
        let logA = projectDir.appendingPathComponent("\(sessionA).jsonl")
        let logB = projectDir.appendingPathComponent("\(sessionB).jsonl")
        try (#"{"type":"user","message":{"role":"user","content":"session A"}}"# + "\n").write(to: logA, atomically: true, encoding: .utf8)
        try (#"{"type":"user","message":{"role":"user","content":"session B"}}"# + "\n").write(to: logB, atomically: true, encoding: .utf8)
        // Make logA newer on disk so heuristic mtime scanning would pick logA unless hook overrides it.
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-5)], ofItemAtPath: logA.path)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: logB.path)

        let registry = HookSessionRegistry()
        let startPayload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "source": "startup",
            "session_id": sessionA,
            "transcript_path": logA.path,
            "cwd": cwd,
            "pid": 44101
        ] as [String: Any])
        let r1 = registry.ingestClaudeHook(data: startPayload)
        XCTAssertEqual(r1.binding?.sessionId, sessionA)
        XCTAssertEqual(r1.event?.state, .idle)

        // Simulating a real `/resume` completion via SessionStart(source: "resume") atomically updates binding to logB.
        let resumePayload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "source": "resume",
            "session_id": sessionB,
            "transcript_path": logB.path,
            "cwd": cwd,
            "pid": 44101
        ] as [String: Any])
        let r2 = registry.ingestClaudeHook(data: resumePayload)
        XCTAssertEqual(r2.binding?.sessionId, sessionB)
        XCTAssertEqual(r2.binding?.source, "resume")

        let provider = ClaudeAgentProvider(projectsRootURL: claudeProjects, hookRegistry: registry)
        let resolved = provider.locateLatestProjectLog(for: cwd, launchArgs: "claude", pid: 44101)
        XCTAssertEqual(resolved?.standardizedFileURL, logB.standardizedFileURL)

        // Permission notification maps to waiting state.
        let notifPayload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "permission_prompt",
            "message": "Claude needs permission to run Bash",
            "session_id": sessionB,
            "cwd": cwd,
            "pid": 44101
        ] as [String: Any])
        let r3 = registry.ingestClaudeHook(data: notifPayload)
        XCTAssertEqual(r3.event?.state, .waiting)

        // SessionEnd clears the active binding.
        let endPayload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionEnd",
            "session_id": sessionB,
            "cwd": cwd,
            "pid": 44101
        ] as [String: Any])
        let r4 = registry.ingestClaudeHook(data: endPayload)
        XCTAssertNil(r4.binding)
        XCTAssertNil(registry.resolveBinding(providerId: "claude", pid: 44101, cwd: cwd))

        // Verify Agy hook ingestion as well.
        let agyLog = tempRoot.appendingPathComponent("agy-transcript.jsonl")
        try (#"{"role":"user","content":"hello"}"# + "\n").write(to: agyLog, atomically: true, encoding: .utf8)
        let agyPayload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "BeforeTool",
            "conversation_id": "agy-conv-1",
            "transcript_path": agyLog.path,
            "cwd": cwd,
            "tool_name": "run_command",
            "pid": 44202
        ] as [String: Any])
        let agyRes = registry.ingestAgyHook(data: agyPayload)
        XCTAssertEqual(agyRes.binding?.sessionId, "agy-conv-1")
        XCTAssertEqual(agyRes.event?.state, .working)
        XCTAssertEqual(
            registry.resolveTranscriptURL(providerId: "agy", pid: 44202)?.standardizedFileURL,
            agyLog.standardizedFileURL
        )
    }

    func testHookSessionRegistryForceReplaceAndUnknownNotificationBehavior() throws {
        let registry = HookSessionRegistry()
        let cwd = "/Users/demo/Workspace/AgentPet"
        let pid: Int32 = 55101
        let t0 = Date()

        // 1. SessionStart binds PID + CWD to sessionA.
        let startA = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "source": "startup",
            "session_id": "sess-A",
            "transcript_path": "/tmp/sess-A.jsonl",
            "cwd": cwd,
            "pid": Int(pid)
        ] as [String: Any])
        _ = registry.ingestClaudeHook(data: startA, now: t0)
        XCTAssertEqual(registry.resolveBinding(providerId: "claude", pid: pid, cwd: cwd)?.sessionId, "sess-A")

        // 2. SessionStart (resume) force-replaces PID + CWD with sessionB.
        let startB = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "source": "resume",
            "session_id": "sess-B",
            "transcript_path": "/tmp/sess-B.jsonl",
            "cwd": cwd,
            "pid": Int(pid)
        ] as [String: Any])
        _ = registry.ingestClaudeHook(data: startB, now: t0.addingTimeInterval(1))
        XCTAssertEqual(registry.resolveBinding(providerId: "claude", pid: pid, cwd: cwd)?.sessionId, "sess-B")

        // 3. A delayed non-SessionStart event from old sessionA (even with a newer timestamp)
        // must NOT overwrite PID or CWD bindings pointing to sessionB.
        let staleEventA = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PostToolUse",
            "tool_name": "Bash",
            "session_id": "sess-A",
            "transcript_path": "/tmp/sess-A.jsonl",
            "cwd": cwd,
            "pid": Int(pid)
        ] as [String: Any])
        _ = registry.ingestClaudeHook(data: staleEventA, now: t0.addingTimeInterval(10))
        XCTAssertEqual(registry.resolveBinding(providerId: "claude", pid: pid, cwd: cwd)?.sessionId, "sess-B")
        XCTAssertEqual(registry.resolveBinding(providerId: "claude", pid: nil, cwd: cwd)?.sessionId, "sess-B")

        // 4. Unrecognized Notification types must NOT default to `.waiting`.
        let unknownNotif = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "info_banner",
            "message": "Tip: press ? for keyboard shortcuts",
            "session_id": "sess-B",
            "cwd": cwd,
            "pid": Int(pid)
        ] as [String: Any])
        let unknownRes = registry.ingestClaudeHook(data: unknownNotif, now: t0.addingTimeInterval(11))
        XCTAssertNil(unknownRes.event)

        // Explicit permission / elicitation notifications still map to `.waiting`, and idle maps to `.idle`.
        let elicitNotif = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "elicitation_dialog",
            "message": "Select a target",
            "session_id": "sess-B",
            "cwd": cwd,
            "pid": Int(pid)
        ] as [String: Any])
        XCTAssertEqual(registry.ingestClaudeHook(data: elicitNotif, now: t0.addingTimeInterval(12)).event?.state, .waiting)

        let idleNotif = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "idle_prompt",
            "message": "Ready",
            "session_id": "sess-B",
            "cwd": cwd,
            "pid": Int(pid)
        ] as [String: Any])
        XCTAssertEqual(registry.ingestClaudeHook(data: idleNotif, now: t0.addingTimeInterval(13)).event?.state, .idle)
    }

}
