import XCTest
import Foundation
@testable import AgentPetCore

final class DetectionTests: XCTestCase {
    func testProcessScannerParsesPsOutput() {
        let sample = """
          PID COMM             ARGS
         1042 /opt/homebrew/bin/node /opt/homebrew/bin/node /opt/homebrew/bin/claude --resume
         2088 agy              agy chat
         3099 /Applications/Claude.app/Contents/MacOS/Claude /Applications/Claude.app/Contents/MacOS/Claude
         4111 grep             grep claude
        """

        let entries = ProcessScanner.parse(output: sample)
        XCTAssertEqual(entries.count, 4)

        let registry = AgentRegistry()
        let matched = entries.compactMap { entry -> (Int32, String)? in
            guard let provider = registry.match(process: entry) else { return nil }
            return (entry.pid, provider.id)
        }

        // Matches Claude Code CLI and agy, while ignoring Claude.app GUI and `grep claude`.
        XCTAssertEqual(matched.count, 2)
        XCTAssertEqual(matched[0].0, 1042)
        XCTAssertEqual(matched[0].1, "claude")
        XCTAssertEqual(matched[1].0, 2088)
        XCTAssertEqual(matched[1].1, "agy")
    }

    func testCwdResolverParsesLsofOutputAndProjectLabels() {
        let sample = """
        p1042
        fcwd
        n/Users/demo/Workspace/my cool app
        p2088
        fcwd
        n/Users/demo/Desktop/測試專案/
        """

        let map = CwdResolver.parse(lsofOutput: sample)
        XCTAssertEqual(map[1042], "/Users/demo/Workspace/my cool app")
        XCTAssertEqual(map[2088], "/Users/demo/Desktop/測試專案/")

        XCTAssertEqual(CwdResolver.projectLabel(for: map[1042], fallbackPid: 1042), "my cool app")
        XCTAssertEqual(CwdResolver.projectLabel(for: map[2088], fallbackPid: 2088), "測試專案")
        XCTAssertEqual(CwdResolver.projectLabel(for: nil, fallbackPid: 999), "pid:999")
    }

    func testClaudeTranscriptStateDetection() {
        let now = Date()

        // 1. User sent prompt 4s ago -> working
        let userLines = [
            #"{"type":"user","message":{"role":"user","content":"Fix the bug"}}"#
        ]
        let s1 = ClaudeAgentProvider.evaluateTranscript(
            lines: userLines,
            mtime: now.addingTimeInterval(-4),
            now: now
        )
        XCTAssertEqual(s1.state, .working)

        // 2. Assistant called Bash tool 15s ago with no tool_result -> waiting for approval / execution
        let toolUseLines = [
            #"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"#
        ]
        let s2 = ClaudeAgentProvider.evaluateTranscript(
            lines: toolUseLines,
            mtime: now.addingTimeInterval(-15),
            now: now
        )
        XCTAssertEqual(s2.state, .waiting)

        // 3. Assistant ended turn 1s ago -> immediately waiting (NOT stuck working)
        let endTurnLines = [
            #"{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done!"}]}}"#
        ]
        let s3 = ClaudeAgentProvider.evaluateTranscript(
            lines: endTurnLines,
            mtime: now.addingTimeInterval(-1),
            now: now
        )
        XCTAssertEqual(s3.state, .waiting)

        // 4. Assistant text block with stop_reason: null 5s ago -> waiting (NOT stuck working for 45s!)
        let nullStopTextLines = [
            #"{"type":"assistant","message":{"role":"assistant","stop_reason":null,"content":[{"type":"text","text":"Finished response"}]}}"#
        ]
        let s4 = ClaudeAgentProvider.evaluateTranscript(
            lines: nullStopTextLines,
            mtime: now.addingTimeInterval(-5),
            now: now
        )
        XCTAssertEqual(s4.state, .waiting)

        // 5. Assistant ended turn 45s ago -> idle
        let s5 = ClaudeAgentProvider.evaluateTranscript(
            lines: endTurnLines,
            mtime: now.addingTimeInterval(-45),
            now: now
        )
        XCTAssertEqual(s5.state, .idle)

        // 6. Interrupted user prompt 2s ago -> immediately idle (NOT stuck typing)
        let interruptedLines = [
            #"{"type":"user","message":{"role":"user","content":"[Request interrupted by user]"}}"#
        ]
        let s6 = ClaudeAgentProvider.evaluateTranscript(
            lines: interruptedLines,
            mtime: now.addingTimeInterval(-2),
            now: now
        )
        XCTAssertEqual(s6.state, .idle)
    }

    func testAgyTranscriptStateDetection() {
        let now = Date()

        // 1. Tool response received 5s ago -> working
        let workingLines = [
            #"{"role":"tool","type":"tool_response","content":"ok"}"#
        ]
        let s1 = AgyAgentProvider.evaluateTranscript(
            lines: workingLines,
            mtime: now.addingTimeInterval(-5),
            now: now
        )
        XCTAssertEqual(s1.state, .working)

        // 2. Explicit ask_question event 20s ago -> waiting
        let waitingLines = [
            #"{"role":"model","type":"ask_question","content":"Which option?"}"#
        ]
        let s2 = AgyAgentProvider.evaluateTranscript(
            lines: waitingLines,
            mtime: now.addingTimeInterval(-20),
            now: now
        )
        XCTAssertEqual(s2.state, .waiting)

        // 3. Model prose mentioning "tool_use" 45s ago -> idle (must NOT falsely trigger tool_call!)
        let proseLines = [
            #"{"role":"model","content":"The log checks \"tool_use\" events."}"#
        ]
        let s3 = AgyAgentProvider.evaluateTranscript(
            lines: proseLines,
            mtime: now.addingTimeInterval(-45),
            now: now
        )
        XCTAssertEqual(s3.state, .idle)
    }

    func testProcessTreeHostResolution() {
        let sample = """
          PID  PPID COMM                                     ARGS
          500     1 /Applications/Zed.app/Contents/MacOS/zed /Applications/Zed.app/Contents/MacOS/zed
          510   500 /bin/zsh                                 -zsh
          520   510 claude                                   claude
          600     1 /Applications/Ghostty.app/Contents/MacOS/ghostty ghostty
          610   600 /bin/zsh                                 -zsh
          620   610 tmux                                     tmux attach
          700     1 tmux                                     tmux new-session
          710   700 /bin/zsh                                 -zsh
          720   710 agy                                      agy
        """

        let table = ProcessTreeResolver.parse(output: sample)
        let guiPids: Set<Int32> = [500, 600]

        // Direct Zed -> zsh -> claude
        XCTAssertEqual(ProcessTreeResolver.findHostAppPid(for: 520, guiAppPids: guiPids, in: table), 500)

        // Detached tmux server -> zsh -> agy resolves via attached tmux client under Ghostty (PID 600)
        XCTAssertEqual(ProcessTreeResolver.findHostAppPid(for: 720, guiAppPids: guiPids, in: table), 600)
    }

    func testProcessStartTimeAndFreshSessionIsolation() throws {
        let now = Date()
        let psWithEtime = """
          PID     ELAPSED COMM   ARGS
         1234       00:10 claude claude
         5678    01:02:03 agy    agy --resume old-session
         9012  1-00:00:05 claude claude
        """
        let entries = ProcessScanner.parse(output: psWithEtime, now: now)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(try XCTUnwrap(entries[0].startedAt).timeIntervalSince(now), -10, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(entries[1].startedAt).timeIntervalSince(now), -3723, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(entries[2].startedAt).timeIntervalSince(now), -86405, accuracy: 0.5)

        // Create a temporary projects directory containing an OLD session JSONL from 5 minutes ago.
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("agentpet-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let cwd = "/Users/demo/repo/my-app"
        let projectDir = tempRoot.appendingPathComponent(ClaudeAgentProvider.encodeProjectPath(cwd), isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let oldLogURL = projectDir.appendingPathComponent("old-session-id.jsonl")
        let oldContent = #"{"type":"user","sessionId":"old-session-id","message":{"role":"user","content":"Old prompt"}}"# + "\n"
        try oldContent.write(to: oldLogURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: oldLogURL.path)

        let provider = ClaudeAgentProvider(projectsRootURL: tempRoot)

        // 1. Fresh Claude started 10s ago WITHOUT --resume must ignore the 5-minute-old JSONL!
        let freshResult = provider.locateLatestProjectLog(
            for: cwd,
            startedAt: now.addingTimeInterval(-10),
            launchArgs: "claude"
        )
        XCTAssertNil(freshResult)

        // 2. Claude started 10s ago WITH --continue or --resume SHOULD load the older JSONL!
        let continuedResult = provider.locateLatestProjectLog(
            for: cwd,
            startedAt: now.addingTimeInterval(-10),
            launchArgs: "claude --continue"
        )
        XCTAssertEqual(continuedResult?.lastPathComponent, "old-session-id.jsonl")

        let explicitResume = provider.locateLatestProjectLog(
            for: cwd,
            startedAt: now.addingTimeInterval(-10),
            launchArgs: "claude --resume old-session-id"
        )
        XCTAssertEqual(explicitResume?.lastPathComponent, "old-session-id.jsonl")

        // 3. `/clear` inside a transcript clears earlier messages from the mini chat drawer,
        //    but a `tool_result` merely quoting `<command-name>/clear</command-name>` must NOT wipe history!
        let clearLines = [
            #"{"type":"user","uuid":"1","message":{"role":"user","content":"Before clear"}}"#,
            #"{"type":"user","uuid":"2","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"#,
            #"{"type":"user","uuid":"3","message":{"role":"user","content":"First after clear"}}"#,
            #"{"type":"user","uuid":"4","message":{"role":"user","content":[{"type":"tool_result","content":"code mentions <command-name>/clear</command-name>"}]}}"#,
            #"{"type":"assistant","uuid":"5","message":{"id":"same-msg","role":"assistant","content":[{"type":"text","text":"First reply"}]}}"#,
            #"{"type":"assistant","uuid":"6","message":{"id":"same-msg","role":"assistant","content":[{"type":"text","text":"Second reply"}]}}"#
        ]
        let parsedAfterClear = ChatTranscriptReader.parseClaudeTranscript(lines: clearLines)
        XCTAssertEqual(parsedAfterClear.messages.count, 3)
        XCTAssertEqual(parsedAfterClear.messages[0].text, "First after clear")
        XCTAssertEqual(parsedAfterClear.messages[1].text, "First reply")
        XCTAssertEqual(parsedAfterClear.messages[2].text, "Second reply")
        XCTAssertNotEqual(parsedAfterClear.messages[1].id, parsedAfterClear.messages[2].id)
    }

    func testUnreadStateTrackerLifecycle() {
        var tracker = UnreadStateTracker()
        let t0 = Date()
        let id = "claude-42"

        // 1. Pre-existing idle session at app startup -> NOT unread (no false alarm spam)
        XCTAssertFalse(
            tracker.evaluate(
                agentId: id,
                state: .idle,
                lastActivity: t0.addingTimeInterval(-180),
                isCurrentlyViewing: false,
                now: t0
            )
        )

        // 2. Agent starts working -> not unread yet
        XCTAssertFalse(
            tracker.evaluate(
                agentId: id,
                state: .working,
                lastActivity: t0.addingTimeInterval(2),
                isCurrentlyViewing: false,
                now: t0.addingTimeInterval(2)
            )
        )

        // 3. Agent finishes working -> waiting -> becomes unread!
        XCTAssertTrue(
            tracker.evaluate(
                agentId: id,
                state: .waiting,
                lastActivity: t0.addingTimeInterval(10),
                isCurrentlyViewing: false,
                now: t0.addingTimeInterval(12)
            )
        )

        // 4. Agent transitions from waiting -> idle without user reading -> STAYS unread!
        XCTAssertTrue(
            tracker.evaluate(
                agentId: id,
                state: .idle,
                lastActivity: t0.addingTimeInterval(10),
                isCurrentlyViewing: false,
                now: t0.addingTimeInterval(60)
            )
        )

        // 5. User clicks to open chat (markAsRead) -> clears unread immediately!
        tracker.markAsRead(agentId: id, lastActivity: t0.addingTimeInterval(10), now: t0.addingTimeInterval(65))
        XCTAssertFalse(
            tracker.evaluate(
                agentId: id,
                state: .idle,
                lastActivity: t0.addingTimeInterval(10),
                isCurrentlyViewing: false,
                now: t0.addingTimeInterval(66)
            )
        )

        // 6. Fast reply finishes between polls (lastActivity jumps ahead of lastRead) -> becomes unread!
        XCTAssertTrue(
            tracker.evaluate(
                agentId: id,
                state: .idle,
                lastActivity: t0.addingTimeInterval(90),
                isCurrentlyViewing: false,
                now: t0.addingTimeInterval(130)
            )
        )

        // 7. Opening chat drawer (`isCurrentlyViewing = true`) keeps it read!
        XCTAssertFalse(
            tracker.evaluate(
                agentId: id,
                state: .idle,
                lastActivity: t0.addingTimeInterval(90),
                isCurrentlyViewing: true,
                now: t0.addingTimeInterval(131)
            )
        )
    }

    func testCodexProviderTranscriptAndResume() throws {
        let provider = CodexAgentProvider()
        let registry = AgentRegistry()

        // 1. Process matching (native binary, vendor binary, node wrapper) & headless filtering
        let nativeCodex = ProcessEntry(pid: 2001, comm: "codex", args: "codex")
        let vendorCodex = ProcessEntry(pid: 2002, comm: "codex-aarch64-apple-darwin", args: "/opt/homebrew/lib/node_modules/@openai/codex/vendor/codex-aarch64-apple-darwin")
        let nodeCodex = ProcessEntry(pid: 2003, comm: "node", args: "node /opt/homebrew/bin/codex")
        let headlessExec = ProcessEntry(pid: 2004, comm: "codex", args: "codex exec resume abc-123 hello")
        let headlessNodeExec = ProcessEntry(pid: 2005, comm: "node", args: "node /opt/homebrew/bin/codex exec hello")
        let grepCodex = ProcessEntry(pid: 2006, comm: "grep", args: "grep codex")

        XCTAssertTrue(provider.matches(process: nativeCodex))
        XCTAssertTrue(provider.matches(process: vendorCodex))
        XCTAssertTrue(provider.matches(process: nodeCodex))
        XCTAssertEqual(registry.match(process: nativeCodex)?.id, "codex")
        XCTAssertFalse(provider.matches(process: headlessExec))
        XCTAssertFalse(provider.matches(process: headlessNodeExec))
        XCTAssertFalse(provider.matches(process: grepCodex))

        // 2. Transcript status evaluation
        let now = Date()
        let workingSnap = CodexAgentProvider.evaluateTranscript(
            lines: [#"{"type":"event_msg","payload":{"type":"user_message","message":"Fix build"}}"#],
            mtime: now.addingTimeInterval(-3),
            now: now
        )
        XCTAssertEqual(workingSnap.state, .working)

        let toolRunning = CodexAgentProvider.evaluateTranscript(
            lines: [#"{"type":"response_item","payload":{"type":"function_call","name":"shell_command","arguments":"{\"command\":\"swift test\"}"}}"#],
            mtime: now.addingTimeInterval(-2),
            now: now
        )
        XCTAssertEqual(toolRunning.state, .working)

        let toolWaiting = CodexAgentProvider.evaluateTranscript(
            lines: [#"{"type":"response_item","payload":{"type":"function_call","name":"shell_command","arguments":"{\"command\":\"swift test\"}"}}"#],
            mtime: now.addingTimeInterval(-12),
            now: now
        )
        XCTAssertEqual(toolWaiting.state, .waiting)

        let turnDoneWaiting = CodexAgentProvider.evaluateTranscript(
            lines: [#"{"type":"event_msg","payload":{"type":"task_complete"}}"#],
            mtime: now.addingTimeInterval(-8),
            now: now
        )
        XCTAssertEqual(turnDoneWaiting.state, .waiting)

        let turnDoneIdle = CodexAgentProvider.evaluateTranscript(
            lines: [#"{"type":"event_msg","payload":{"type":"task_complete"}}"#],
            mtime: now.addingTimeInterval(-60),
            now: now
        )
        XCTAssertEqual(turnDoneIdle.state, .idle)

        let abortedIdle = CodexAgentProvider.evaluateTranscript(
            lines: [#"{"type":"event_msg","payload":{"type":"turn_aborted"}}"#],
            mtime: now.addingTimeInterval(-1),
            now: now
        )
        XCTAssertEqual(abortedIdle.state, .idle)

        // 3. Session discovery by cwd + fresh session isolation
        let fm = FileManager.default
        let tempSessions = fm.temporaryDirectory.appendingPathComponent("agentpet-codex-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempSessions) }

        let dayDir = tempSessions.appendingPathComponent("2026/12/28", isDirectory: true)
        try fm.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let targetCwd = "/Users/demo/repo/codex-app"
        let oldRollout = dayDir.appendingPathComponent("rollout-2026-12-28T01-00-00-0196c3a4-8b2f-7d31-9a1e-4b5c6d7e8f90.jsonl")
        let rolloutContent = #"{"type":"session_meta","payload":{"id":"0196c3a4-8b2f-7d31-9a1e-4b5c6d7e8f90","cwd":"/Users/demo/repo/codex-app"}}"# + "\n"
        try rolloutContent.write(to: oldRollout, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: oldRollout.path)

        let scopedProvider = CodexAgentProvider(sessionsRootURL: tempSessions)
        XCTAssertNil(scopedProvider.locateLatestSessionLog(for: targetCwd, startedAt: now.addingTimeInterval(-10), launchArgs: "codex"))
        let resumedLog = scopedProvider.locateLatestSessionLog(for: targetCwd, startedAt: now.addingTimeInterval(-10), launchArgs: "codex resume")
        XCTAssertEqual(resumedLog?.lastPathComponent, oldRollout.lastPathComponent)

        // 4. Codex chat transcript parsing (session_meta ID, noise filtering, deduplication, tool call summary)
        let codexLines = [
            #"{"type":"session_meta","payload":{"id":"codex-sess-777","cwd":"/Users/demo/repo/codex-app"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>\n<cwd>/Users/demo/repo/codex-app</cwd>\n</environment_context>"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"幫我跑測試"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"幫我跑測試"}]}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","call_id":"call_1","name":"shell_command","arguments":"{\"cmd\":\"swift test\"}"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"全部測試通過！"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"全部測試通過！"}}"#
        ]
        let parsed = ChatTranscriptReader.parseCodexTranscript(lines: codexLines)
        XCTAssertEqual(parsed.sessionId, "codex-sess-777")
        XCTAssertEqual(parsed.messages.count, 3)
        XCTAssertEqual(parsed.messages[0].role, .user)
        XCTAssertEqual(parsed.messages[0].text, "幫我跑測試")
        XCTAssertEqual(parsed.messages[1].role, .tool)
        XCTAssertEqual(parsed.messages[1].text, "shell_command: swift test")
        XCTAssertEqual(parsed.messages[2].role, .assistant)
        XCTAssertEqual(parsed.messages[2].text, "全部測試通過！")
    }

    func testShellRunnerLoginEnvParsing() {
        let raw = """
        noisy motd line
        __AP_ENV_BEGIN__
        PATH=/opt/nvm/bin:/usr/bin
        FOO=bar=baz

        not_a_kv_line
        BAD KEY=should_skip
        =empty_key
        __AP_ENV_END__
        trailing=ignored
        """
        let parsed = ShellRunner.parseLineDelimitedEnvironment(raw)
        XCTAssertEqual(parsed["PATH"], "/opt/nvm/bin:/usr/bin")
        XCTAssertEqual(parsed["FOO"], "bar=baz")
        XCTAssertNil(parsed["noisy motd line"])
        XCTAssertNil(parsed["BAD KEY"])
        XCTAssertNil(parsed["trailing"])
        XCTAssertEqual(parsed.count, 2)

        let merged = ShellRunner.mergePaths(["/custom/bin", "/usr/bin:/custom/bin", "/opt/homebrew/bin"])
        XCTAssertEqual(merged, "/custom/bin:/usr/bin:/opt/homebrew/bin")
    }

    func testShellRunnerLoginShellEnvironmentLive() {
        let env = ShellRunner.loginShellEnvironment()
        XCTAssertFalse(env.isEmpty)
        let path = env["PATH"] ?? ""
        XCTAssertFalse(path.isEmpty)
        XCTAssertTrue(path.split(separator: ":").contains("/usr/bin"))
    }

    func testShellRunnerTimeoutReturnsPromptly() {
        let start = Date()
        let res = ShellRunner.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.3)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(res.succeeded)
        XCTAssertEqual(res.launchError, "指令執行逾時")
        XCTAssertGreaterThanOrEqual(elapsed, 0.25)
        XCTAssertLessThan(elapsed, 1.5)
    }

    func testShellRunnerLargeStderrAndStdoutNoDeadlock() {
        // Write > 96KB to stderr AND > 96KB to stdout (> 64KB OS pipe buffer) to verify concurrent draining.
        let script = "dd if=/dev/zero bs=1024 count=96 2>/dev/null | tr '\\0' 'E' >&2; dd if=/dev/zero bs=1024 count=96 2>/dev/null | tr '\\0' 'O'"
        let res = ShellRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: 5.0)
        XCTAssertTrue(res.succeeded)
        XCTAssertNil(res.launchError)
        XCTAssertGreaterThanOrEqual(res.stderr.count, 96 * 1024)
        XCTAssertGreaterThanOrEqual(res.stdout.count, 96 * 1024)
    }

    func testClaudeSameRepoSessionIsolationBySessionIdAndCreationDate() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("agentpet-claude-iso-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let cwd = "/Users/demo/Workspace/AgentPet-Orchestrator"
        let projectDir = tempRoot.appendingPathComponent(ClaudeAgentProvider.encodeProjectPath(cwd), isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let now = Date()
        let managerUUID = "11111111-1111-4111-8111-111111111111"
        let workerUUID = "22222222-2222-4222-8222-222222222222"

        XCTAssertEqual(
            ClaudeAgentProvider.explicitBoundSessionId(args: "claude --model sonnet --session-id \(workerUUID)"),
            workerUUID
        )
        XCTAssertEqual(
            ClaudeAgentProvider.explicitSessionId(args: "claude --session-id=\(workerUUID)"),
            workerUUID
        )

        // Create manager transcript: created 10m ago, modified RIGHT NOW (actively conversing in same repo).
        let managerLogURL = projectDir.appendingPathComponent("\(managerUUID).jsonl")
        let managerContent = #"{"type":"user","sessionId":"11111111-1111-4111-8111-111111111111","message":{"role":"user","content":"Manager prompt"}}"# + "\n"
        try managerContent.write(to: managerLogURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([
            .creationDate: now.addingTimeInterval(-600),
            .modificationDate: now
        ], ofItemAtPath: managerLogURL.path)

        let provider = ClaudeAgentProvider(projectsRootURL: tempRoot)

        // 1. Before worker's own JSONL exists on disk, `--session-id` MUST return nil (never steal manager's transcript!).
        let beforeWorkerLog = provider.locateLatestProjectLog(
            for: cwd,
            startedAt: now.addingTimeInterval(-5),
            launchArgs: "claude --model sonnet --session-id \(workerUUID)"
        )
        XCTAssertNil(beforeWorkerLog)

        // 2. Even without `--session-id`, a fresh worker started 5s ago MUST reject manager's older-created JSONL
        //    despite manager's brand-new mtime.
        let freshWithoutFlag = provider.locateLatestProjectLog(
            for: cwd,
            startedAt: now.addingTimeInterval(-5),
            launchArgs: "claude"
        )
        XCTAssertNil(freshWithoutFlag)

        // 3. Once worker's JSONL exists (even with an older mtime than manager's active log), `--session-id`
        //    returns the exact worker JSONL and never the manager's.
        let workerLogURL = projectDir.appendingPathComponent("\(workerUUID).jsonl")
        let workerContent = #"{"type":"assistant","sessionId":"22222222-2222-4222-8222-222222222222","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"WORKER-ONLY-OK"}]}}"# + "\n"
        try workerContent.write(to: workerLogURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([
            .creationDate: now.addingTimeInterval(-4),
            .modificationDate: now.addingTimeInterval(-2)
        ], ofItemAtPath: workerLogURL.path)

        let matchedWorkerLog = provider.locateLatestProjectLog(
            for: cwd,
            startedAt: now.addingTimeInterval(-5),
            launchArgs: "claude --model sonnet --session-id \(workerUUID)"
        )
        XCTAssertEqual(matchedWorkerLog?.lastPathComponent, "\(workerUUID).jsonl")
    }

    func testProcessTreeDescendantsBottomUpAndCycleSafe() {
        let sample = """
          PID  PPID COMM       ARGS
          100     1 claude     claude
          200   100 zsh        zsh -c sleep 117
          300   200 sleep      sleep 117
          201   100 node       node helper.js
          999     1 other      other
        """
        let table = ProcessTreeResolver.parse(output: sample)
        let desc = ProcessTreeResolver.descendants(of: 100, in: table).map(\.pid)
        XCTAssertEqual(Set(desc), Set([200, 201, 300]))
        XCTAssertFalse(desc.contains(100))
        XCTAssertFalse(desc.contains(999))
        // Deepest leaf (300) must appear BEFORE its parent (200) in bottom-up order.
        XCTAssertLessThan(desc.firstIndex(of: 300) ?? Int.max, desc.firstIndex(of: 200) ?? -1)

        // Cycle safety: A -> B -> A must terminate without looping infinitely.
        let cyclic: [Int32: ProcessTreeNode] = [
            10: ProcessTreeNode(pid: 10, ppid: 20, comm: "a", args: "a"),
            20: ProcessTreeNode(pid: 20, ppid: 10, comm: "b", args: "b")
        ]
        XCTAssertEqual(ProcessTreeResolver.descendants(of: 10, in: cyclic).map(\.pid), [20])
    }

    func testAgyAgentProviderOnlyExcludesAcpSubcommandPosition() {
        let provider = AgyAgentProvider()

        // Subcommand `acp` is excluded for direct binary and script-runtime invocations.
        XCTAssertFalse(provider.matches(process: ProcessEntry(pid: 601, comm: "agy", args: "agy acp")))
        XCTAssertFalse(provider.matches(process: ProcessEntry(pid: 602, comm: "antigravity-cli", args: "/usr/local/bin/antigravity-cli acp")))
        XCTAssertFalse(provider.matches(process: ProcessEntry(pid: 603, comm: "node", args: "node /usr/local/bin/agy acp")))

        // Arguments or paths containing `"acp"` outside the subcommand slot must NOT be falsely excluded.
        XCTAssertTrue(provider.matches(process: ProcessEntry(pid: 604, comm: "agy", args: "agy --dir /tmp/acp")))
        XCTAssertTrue(provider.matches(process: ProcessEntry(pid: 605, comm: "agy", args: "agy --workspace acp")))
        XCTAssertTrue(provider.matches(process: ProcessEntry(pid: 606, comm: "agy", args: "agy chat acp")))
        XCTAssertTrue(provider.matches(process: ProcessEntry(pid: 607, comm: "node", args: "node /usr/local/bin/agy --dir /tmp/acp")))
        XCTAssertTrue(provider.matches(process: ProcessEntry(pid: 608, comm: "node", args: "node /usr/local/bin/agy chat acp")))
    }

}
