import XCTest
@testable import AgentPetCore

final class AgentPetCoreTests: XCTestCase {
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

    func testMinecraftAvatarCombinations() {
        XCTAssertEqual(MinecraftHairstyle.allCases.count, 10)
        XCTAssertEqual(MinecraftSkinTone.allCases.count, 5)

        // Generate 50 unique avatars using `avoiding:` and confirm all 50 combinations are covered.
        var seen: Set<MinecraftAvatar> = []
        for _ in 0..<50 {
            let next = MinecraftAvatar.random(avoiding: seen)
            XCTAssertFalse(seen.contains(next))
            seen.insert(next)
        }
        XCTAssertEqual(seen.count, 50)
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

    func testAnimeCharacterCatalogAndModes() {
        XCTAssertEqual(AnimeCharacter.allCases.count, 15)
        XCTAssertEqual(AnimeCharacter.chiikawa.displayName, "吉伊卡哇")
        XCTAssertEqual(AnimeCharacter.hachiware.displayName, "小八貓")
        XCTAssertEqual(AnimeCharacter.usagi.displayName, "烏薩奇")

        // Ensure `.animeOnly` covers all 15 unique anime characters without duplicates.
        var seenAnime: Set<PetAvatar> = []
        for _ in 0..<15 {
            let picked = PetAvatar.random(mode: .animeOnly, avoiding: seenAnime)
            if case .anime = picked {
                XCTAssertFalse(seenAnime.contains(picked))
                seenAnime.insert(picked)
            } else {
                XCTFail("Expected anime avatar in .animeOnly mode")
            }
        }
        XCTAssertEqual(seenAnime.count, 15)

        // Ensure `.minecraftOnly` always returns Minecraft avatars.
        let mcPick = PetAvatar.random(mode: .minecraftOnly)
        if case .minecraft = mcPick {
            XCTAssertFalse(mcPick.summaryLabel.isEmpty)
        } else {
            XCTFail("Expected minecraft avatar in .minecraftOnly mode")
        }
    }

    func testChatTranscriptReaderAndResumeBuilder() {
        let lines = [
            #"{"type":"user","sessionId":"sess-abc-123","uuid":"u1","message":{"role":"user","content":"幫我跑測試"}}"#,
            #"{"type":"assistant","sessionId":"sess-abc-123","uuid":"a1","message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"swift test"}},{"type":"text","text":"全部測試通過！"}]}}"#
        ]

        let parsed = ChatTranscriptReader.parseClaudeTranscript(lines: lines)
        XCTAssertEqual(parsed.sessionId, "sess-abc-123")
        XCTAssertEqual(parsed.messages.count, 3)
        XCTAssertEqual(parsed.messages[0].role, .user)
        XCTAssertEqual(parsed.messages[0].text, "幫我跑測試")
        XCTAssertEqual(parsed.messages[1].role, .tool)
        XCTAssertEqual(parsed.messages[1].text, "Bash: swift test")
        XCTAssertEqual(parsed.messages[2].role, .assistant)
        XCTAssertEqual(parsed.messages[2].text, "全部測試通過！")

        let claudeWithSession = AgentResumeCommandBuilder.build(
            providerId: "claude",
            sessionId: "sess-abc-123",
            prompt: "繼續下一步"
        )
        XCTAssertEqual(claudeWithSession.executableName, "claude")
        XCTAssertEqual(claudeWithSession.arguments, ["--resume", "sess-abc-123", "-p", "繼續下一步"])

        let claudeFallback = AgentResumeCommandBuilder.build(
            providerId: "claude",
            sessionId: nil,
            prompt: "你好"
        )
        XCTAssertEqual(claudeFallback.arguments, ["--continue", "-p", "你好"])
    }

    func testTmuxPaneMatchingAndHeadlessFilter() {
        let panesRaw = """
        ap-100-1\t%0\t800\t/dev/ttys004
        ap-200-2\t%1\t900\t/dev/ttys007
        """
        let panes = TerminalInputInjector.parseTmuxPanes(output: panesRaw)
        XCTAssertEqual(panes.count, 2)
        XCTAssertEqual(panes[0].sessionName, "ap-100-1")
        XCTAssertEqual(panes[0].paneId, "%0")

        let psRaw = """
          PID  PPID COMM                                        ARGS
          500     1 /Applications/Zed.app/Contents/MacOS/zed    /Applications/Zed.app/Contents/MacOS/zed
          510   500 /bin/zsh                                    -zsh
          520   510 tmux                                        tmux attach -t ap-200-2
          600     1 /Applications/Ghostty.app/Contents/MacOS/ghostty ghostty
          610   600 /bin/zsh                                    -zsh
          620   610 tmux                                        tmux attach -t ap-100-1
          700     1 tmux                                        tmux new-session
          800   700 claude                                      claude
          900   700 /bin/zsh                                    -zsh
          910   900 claude                                      claude --resume abc
        """
        let table = ProcessTreeResolver.parse(output: psRaw)

        // Direct PID match (PID 800 == pane_pid 800)
        let p1 = TerminalInputInjector.matchTmuxPane(for: 800, agentTty: nil, panes: panes, table: table)
        XCTAssertEqual(p1?.paneId, "%0")

        // Ancestor match (PID 910 -> zsh 900 == pane_pid 900)
        let p2 = TerminalInputInjector.matchTmuxPane(for: 910, agentTty: nil, panes: panes, table: table)
        XCTAssertEqual(p2?.paneId, "%1")

        // Multi-session host lookup resolves PID 910 -> ap-200-2 -> Zed (PID 500) rather than Ghostty (PID 600)
        let host = ProcessTreeResolver.findHostAppPid(
            for: 910,
            guiAppPids: [500, 600],
            in: table,
            preferredTmuxSession: "ap-200-2"
        )
        XCTAssertEqual(host, 500)

        // Headless `-p` / `--print` invocations must be ignored so `--resume -p` never creates duplicate buddies
        let registry = AgentRegistry()
        let headlessClaude = ProcessEntry(pid: 999, comm: "claude", args: "claude --resume sess-1 -p hello")
        let headlessAgy = ProcessEntry(pid: 1000, comm: "agy", args: "agy --resume sess-2 -p hi")
        XCTAssertNil(registry.match(process: headlessClaude))
        XCTAssertNil(registry.match(process: headlessAgy))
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
                isDemo: false,
                demoDefaultUnread: false,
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
                isDemo: false,
                demoDefaultUnread: false,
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
                isDemo: false,
                demoDefaultUnread: false,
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
                isDemo: false,
                demoDefaultUnread: false,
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
                isDemo: false,
                demoDefaultUnread: false,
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
                isDemo: false,
                demoDefaultUnread: false,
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
                isDemo: false,
                demoDefaultUnread: false,
                isCurrentlyViewing: true,
                now: t0.addingTimeInterval(131)
            )
        )
    }

    func testAgentLauncherCommandBuilding() {
        let args = AgentLauncher.buildDetachedTmuxArguments(
            sessionName: "ap-gui-12345",
            directoryPath: "/Users/demo/My Project",
            cliPath: "/opt/homebrew/bin/claude",
            pathEnv: "/opt/homebrew/bin:/usr/bin"
        )
        XCTAssertEqual(args.first, "new-session")
        XCTAssertTrue(args.contains("-d"))
        XCTAssertTrue(args.contains("ap-gui-12345"))
        XCTAssertTrue(args.contains("/Users/demo/My Project"))
        XCTAssertTrue(args.contains("/opt/homebrew/bin/claude"))
        XCTAssertTrue(args.contains("status"))
        XCTAssertTrue(args.contains("mouse"))

        XCTAssertEqual(
            AgentLauncher.shellSingleQuoted("/Users/o'neil/my repo"),
            "'/Users/o'\\''neil/my repo'"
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

        // 5. Codex headless resume command builder
        let codexResume = AgentResumeCommandBuilder.build(
            providerId: "codex",
            sessionId: "codex-sess-777",
            prompt: "繼續優化"
        )
        XCTAssertEqual(codexResume.executableName, "codex")
        XCTAssertEqual(codexResume.arguments, ["exec", "resume", "codex-sess-777", "繼續優化"])

        let codexNewExec = AgentResumeCommandBuilder.build(
            providerId: "codex",
            sessionId: nil,
            prompt: "檢查 README"
        )
        XCTAssertEqual(codexNewExec.executableName, "codex")
        XCTAssertEqual(codexNewExec.arguments, ["exec", "檢查 README"])
    }

    func testDockGridLayoutChunking() {
        XCTAssertEqual(DockLayoutMode.grid3.columns, 3)
        XCTAssertEqual(DockLayoutMode.grid4.columns, 4)
        XCTAssertNil(DockLayoutMode.horizontal.columns)

        XCTAssertEqual(DockGridLayout.chunkRows([Int](), columns: 3), [])
        XCTAssertEqual(DockGridLayout.chunkRows([1, 2], columns: 3), [[1, 2]])
        XCTAssertEqual(
            DockGridLayout.chunkRows([1, 2, 3, 4, 5, 6, 7, 8, 9], columns: 3),
            [[1, 2, 3], [4, 5, 6], [7, 8, 9]]
        )
        XCTAssertEqual(
            DockGridLayout.chunkRows([1, 2, 3, 4, 5], columns: 3),
            [[1, 2, 3], [4, 5]]
        )
        XCTAssertEqual(
            DockGridLayout.chunkRows([1, 2, 3, 4, 5], columns: 4),
            [[1, 2, 3, 4], [5]]
        )
    }

    func testModelSwitchingCatalogAndCommands() {
        // 1. Launch flags per provider
        XCTAssertEqual(AgentModelCatalog.launchArguments(for: "claude", model: "opus"), ["--model", "opus"])
        XCTAssertEqual(AgentModelCatalog.launchArguments(for: "codex", model: "gpt-5.4"), ["-m", "gpt-5.4"])
        XCTAssertEqual(AgentModelCatalog.launchArguments(for: "agy", model: "pro"), ["--model", "pro"])
        XCTAssertEqual(AgentModelCatalog.launchArguments(for: "claude", model: ""), [])

        // 2. Interactive `/model` slash commands
        XCTAssertEqual(AgentModelCatalog.interactiveSwitchCommand(for: "claude", model: "sonnet"), "/model sonnet")
        XCTAssertEqual(AgentModelCatalog.interactiveSwitchCommand(for: "claude", model: nil), "/model default")
        XCTAssertEqual(AgentModelCatalog.interactiveSwitchCommand(for: "codex", model: "gpt-5.3-codex"), "/model gpt-5.3-codex")
        XCTAssertEqual(AgentModelCatalog.interactiveSwitchCommand(for: "codex", model: ""), "/model")

        // 3. Short model display formatting
        XCTAssertEqual(AgentModelCatalog.shortDisplayName(for: "claude-sonnet-4-6-20260115"), "sonnet-4-6")
        XCTAssertEqual(AgentModelCatalog.shortDisplayName(for: "gpt-5.3-codex"), "gpt-5.3-codex")

        // 4. Transcript model detection (Claude & Codex & launch args)
        let claudeModelLines = [
            #"{"type":"assistant","uuid":"a1","message":{"id":"m1","role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"Hi"}]}}"#
        ]
        XCTAssertEqual(ChatTranscriptReader.parseClaudeTranscript(lines: claudeModelLines).model, "claude-opus-5-5")

        let codexModelLines = [
            #"{"type":"turn_context","payload":{"model":"gpt-5.4","cwd":"/repo"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"Done"}}"#
        ]
        XCTAssertEqual(ChatTranscriptReader.parseCodexTranscript(lines: codexModelLines).model, "gpt-5.4")

        XCTAssertEqual(ChatTranscriptReader.extractModelFromLaunchArgs("claude --model opus"), "opus")
        XCTAssertEqual(ChatTranscriptReader.extractModelFromLaunchArgs("codex -m gpt-5.4"), "gpt-5.4")
        XCTAssertEqual(ChatTranscriptReader.extractModelFromLaunchArgs("agy --model=pro"), "pro")

        // 5. Headless resume command with model override (note Codex `-m` sits between `exec` and `resume`)
        let claudeResumeWithModel = AgentResumeCommandBuilder.build(
            providerId: "claude",
            sessionId: "sess-1",
            prompt: "Hello",
            model: "opus"
        )
        XCTAssertEqual(claudeResumeWithModel.arguments, ["--resume", "sess-1", "--model", "opus", "-p", "Hello"])

        let codexResumeWithModel = AgentResumeCommandBuilder.build(
            providerId: "codex",
            sessionId: "sess-2",
            prompt: "Hello",
            model: "gpt-5.4"
        )
        XCTAssertEqual(codexResumeWithModel.arguments, ["exec", "-m", "gpt-5.4", "resume", "sess-2", "Hello"])

        let agyResumeWithModel = AgentResumeCommandBuilder.build(
            providerId: "agy",
            sessionId: nil,
            prompt: "Hello",
            model: "flash"
        )
        XCTAssertEqual(agyResumeWithModel.arguments, ["--model", "flash", "-p", "Hello"])

        // 6. Detached tmux launcher places `-x 140 -y 40` and `--` before CLI path when passing `-m` / `--model`
        let tmuxArgs = AgentLauncher.buildDetachedTmuxArguments(
            sessionName: "ap-gui-999",
            directoryPath: "/Users/demo/repo",
            cliPath: "/opt/homebrew/bin/codex",
            cliArguments: ["-m", "gpt-5.4"],
            pathEnv: "/opt/homebrew/bin:/usr/bin"
        )
        XCTAssertTrue(tmuxArgs.contains("-x"))
        XCTAssertTrue(tmuxArgs.contains("140"))
        XCTAssertTrue(tmuxArgs.contains("-y"))
        XCTAssertTrue(tmuxArgs.contains("40"))
        XCTAssertTrue(tmuxArgs.contains("--"))
        if let sepIdx = tmuxArgs.firstIndex(of: "--") {
            XCTAssertEqual(tmuxArgs[sepIdx + 1], "/opt/homebrew/bin/codex")
            XCTAssertEqual(tmuxArgs[sepIdx + 2], "-m")
            XCTAssertEqual(tmuxArgs[sepIdx + 3], "gpt-5.4")
        } else {
            XCTFail("Expected `--` separator before CLI arguments")
        }

        // 7. Interactive resume relaunch args (for safe background model switching without `/model`)
        XCTAssertEqual(
            AgentModelCatalog.interactiveResumeLaunchArguments(for: "claude", sessionId: "s-1", model: "opus"),
            ["--resume", "s-1", "--model", "opus"]
        )
        XCTAssertEqual(
            AgentModelCatalog.interactiveResumeLaunchArguments(for: "codex", sessionId: "s-2", model: "gpt-5.4"),
            ["-m", "gpt-5.4", "resume", "s-2"]
        )
        XCTAssertEqual(
            AgentModelCatalog.interactiveResumeLaunchArguments(for: "codex", sessionId: nil, model: "gpt-5.4"),
            ["-m", "gpt-5.4"]
        )

        // 8. SlashCommandGuard blocks crash-prone interactive TUI commands & intercepts `/model`
        XCTAssertEqual(SlashCommandGuard.evaluate("/model"), .routeToModelSwitch(model: nil))
        XCTAssertEqual(SlashCommandGuard.evaluate("/model opus"), .routeToModelSwitch(model: "opus"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/config"), .blockInteractiveTUI(command: "/config"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/mcp"), .blockInteractiveTUI(command: "/mcp"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/clear"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("幫我檢查一下這個檔案"), .allow)

        // 9. Capture-pane unsubmitted prompt detection (catches swallowed Enter in Ink/Ratatui)
        XCTAssertTrue(
            TerminalInputInjector.isTextStillUnsubmitted(
                sentText: "幫我檢查測試",
                paneTail: "Claude Code\n❯ 幫我檢查測試\n"
            )
        )
        XCTAssertFalse(
            TerminalInputInjector.isTextStillUnsubmitted(
                sentText: "幫我檢查測試",
                paneTail: "❯ \nThinking...\n"
            )
        )
    }

    func testLivePaneActivityParsing() {
        let workingClaude = TerminalInputInjector.parsePaneActivity(
            paneTail: """
            ✻ Pondering the codebase... (4s · esc to interrupt)
            """
        )
        XCTAssertTrue(workingClaude.isBusy)
        XCTAssertEqual(workingClaude.detailText, "Pondering the codebase... (4s · esc to interrupt)")

        let workingCodex = TerminalInputInjector.parsePaneActivity(
            paneTail: """
            • Working (8s • esc to interrupt)
            """
        )
        XCTAssertTrue(workingCodex.isBusy)

        let trustPrompt = TerminalInputInjector.parsePaneActivity(
            paneTail: """
            Do you trust the files in this folder?
            1. Yes, proceed
            2. No, exit
            """
        )
        XCTAssertTrue(trustPrompt.isWaitingApproval)
        XCTAssertFalse(trustPrompt.isBusy)

        let toolApproval = TerminalInputInjector.parsePaneActivity(
            paneTail: """
            Bash(swift test)
            Do you want to proceed?
            1. Yes, allow once
            """
        )
        XCTAssertTrue(toolApproval.isWaitingApproval)

        let idlePane = TerminalInputInjector.parsePaneActivity(
            paneTail: """
            Done! All tests pass.
            ✻ Baked for 12s
            ────────────────────────
            ❯ 
              ? for shortcuts
            """
        )
        XCTAssertEqual(idlePane.kind, .idlePrompt)
        XCTAssertFalse(idlePane.isBusy)
        XCTAssertFalse(idlePane.isWaitingApproval)

        let idleCodexPane = TerminalInputInjector.parsePaneActivity(
            paneTail: """
            • Updated README.md cleanly.
            › 
            """
        )
        XCTAssertEqual(idleCodexPane.kind, .idlePrompt)
        XCTAssertFalse(idleCodexPane.isBusy)
    }

    func testSmartApprovalKeystrokesForFolderTrust() {
        // 1. Claude Code v2.1.330+ unnumbered trust dialog defaulting to `❯ No, exit` -> must send Down + C-m!
        let unnumberedClaudeTrust = """
        Accessing workspace:
        /Users/demo/new-repo
        Quick safety check: Is this a project you created or one you
        trust? (Like your own code, a well-known open source
        project, or work from your team). If not, take a moment to
        review what's in this folder first.
        Claude Code'll be able to read, edit, and execute files here.
        Learn more
        ❯ No, exit
          Yes, I trust this folder
        enter to confirm · esc to cancel
        """
        XCTAssertTrue(TerminalInputInjector.parsePaneActivity(paneTail: unnumberedClaudeTrust).isWaitingApproval)
        let unnumberedAnalysis = TerminalInputInjector.analyzeApprovalMenu(paneTail: unnumberedClaudeTrust)
        XCTAssertTrue(unnumberedAnalysis.hasMenu)
        XCTAssertTrue(unnumberedAnalysis.selectedIsNegative)
        XCTAssertFalse(unnumberedAnalysis.selectedIsPositive)
        XCTAssertEqual(unnumberedAnalysis.moveKeys, ["Down"])
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: unnumberedClaudeTrust), ["Down", "C-m"])

        // 2. Box-bordered Claude Code trust dialog (`│ ... │`) -> borders stripped, still detects Down + C-m!
        let boxedClaudeTrust = """
        ╭──────────────────────────────────────────────────────────────╮
        │ Accessing workspace: /Users/demo/brand-new-folder            │
        │ Quick safety check: Is this a project you created or one you │
        │ trust?                                                       │
        │                                                              │
        │ ❯ No, exit                                                   │
        │   Yes, I trust this folder                                   │
        │                                                              │
        │ enter to confirm · esc to cancel                             │
        ╰──────────────────────────────────────────────────────────────╯
        """
        XCTAssertTrue(TerminalInputInjector.parsePaneActivity(paneTail: boxedClaudeTrust).isWaitingApproval)
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: boxedClaudeTrust), ["Down", "C-m"])

        // 3. Numbered Claude Code trust dialog defaulting to `❯ 1. No, exit` -> Down + C-m!
        let numberedClaudeTrust = """
        Accessing workspace: /Users/demo/new-repo
        Quick safety check: Is this a project you created or one you trust?
        ❯ 1. No, exit
          2. Yes, I trust this folder
        """
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: numberedClaudeTrust), ["Down", "C-m"])

        // 4. Cursor already moved onto `❯ Yes, I trust this folder` -> C-m only!
        let afterDownMoved = """
          No, exit
        ❯ Yes, I trust this folder
        enter to confirm · esc to cancel
        """
        let movedAnalysis = TerminalInputInjector.analyzeApprovalMenu(paneTail: afterDownMoved)
        XCTAssertTrue(movedAnalysis.selectedIsPositive)
        XCTAssertFalse(movedAnalysis.selectedIsNegative)
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: afterDownMoved), ["C-m"])

        // 5. Cursor sitting on option 2 (`No, exit`) below option 1 (`Yes, I trust this folder`) -> Up + C-m!
        let reversedTrust = """
        Do you trust the files in this folder?
          Yes, I trust this folder
        ❯ No, exit
        """
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: reversedTrust), ["Up", "C-m"])

        // 6. Codex CLI trust dialog (`› 1. Trust and continue / 2. Quit`) -> C-m only!
        let codexTrust = """
        Do you trust the contents of this directory?
        › 1. Trust and continue
          2. Quit
        """
        XCTAssertTrue(TerminalInputInjector.parsePaneActivity(paneTail: codexTrust).isWaitingApproval)
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: codexTrust), ["C-m"])

        // 7. Legacy Claude Code / tool permission where `Yes` is already focused -> C-m only!
        let yesAlreadySelected = """
        Do you want to proceed?
        ❯ 1. Yes, allow once
          2. Yes, allow for this session
          3. No, exit
        """
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: yesAlreadySelected), ["C-m"])

        // 8. Safety fallback: even if only `❯ No, exit` is parsed, NEVER return bare `["C-m"]`!
        let negativeOnly = """
        Quick safety check
        ❯ No, exit
        """
        XCTAssertEqual(TerminalInputInjector.planApprovalKeystrokes(paneTail: negativeOnly), ["Down", "C-m"])
    }

    func testPendingMessageReconciliationPreventsDuplicateFlash() {
        let now = Date()
        let oldUser = ChatMessage(id: "u-old", role: .user, text: "ok", timestamp: now.addingTimeInterval(-60))

        // 1. Even while still `.sending`, once a NEW on-disk user message arrives, reconcile it immediately!
        let sendingItem = PendingOutgoingMessage(id: "p1", text: "第一行\n第二行", state: .sending)
        let newMultilineOnDisk = ChatMessage(id: "u-new-1", role: .user, text: "第一行 第二行", timestamp: now)
        let r1 = AgentChatSessionStore.filterReconciledPendingMessages(
            pending: [sendingItem],
            diskMessages: [oldUser, newMultilineOnDisk],
            baselineUserIdsByPendingId: ["p1": ["u-old"]],
            now: now
        )
        XCTAssertTrue(r1.remaining.isEmpty)
        XCTAssertEqual(r1.reconciledIds, ["p1"])

        // 2. Repeated identical text ("ok") must NOT be falsely removed by an older baseline "ok" before the new one appears.
        let sendingRepeat = PendingOutgoingMessage(id: "p2", text: "ok", state: .sending)
        let r2 = AgentChatSessionStore.filterReconciledPendingMessages(
            pending: [sendingRepeat],
            diskMessages: [oldUser],
            baselineUserIdsByPendingId: ["p2": ["u-old"]],
            now: now
        )
        XCTAssertEqual(r2.remaining.count, 1)
        XCTAssertTrue(r2.reconciledIds.isEmpty)

        // 3. Queued item behind a sending item with the same text stays queued while only the sending item reconciles.
        let queuedRepeat = PendingOutgoingMessage(id: "p3", text: "ok", state: .queued)
        let newRepeatOnDisk = ChatMessage(id: "u-new-2", role: .user, text: "ok", timestamp: now)
        let r3 = AgentChatSessionStore.filterReconciledPendingMessages(
            pending: [sendingRepeat, queuedRepeat],
            diskMessages: [oldUser, newRepeatOnDisk],
            baselineUserIdsByPendingId: ["p2": ["u-old"]],
            now: now
        )
        XCTAssertEqual(r3.remaining.map(\.id), ["p3"])
        XCTAssertEqual(r3.reconciledIds, ["p2"])
    }

    func testMarkdownBlockParser() {
        let sample = """
        查單正常了：從 500 變成 `404 NOT_FOUND`，**`SELECT` 權限和表都沒問題**。

        ```bash
        ! curl -sS -X POST 'http://example.com'
        ```

        - **成功**：會回傳 `clientId`。
        - **逾時或 `UNKNOWN`**：先別重送。
        """

        let blocks = MarkdownBlockParser.parse(sample)
        XCTAssertEqual(blocks, [
            .paragraph(text: "查單正常了：從 500 變成 `404 NOT_FOUND`，**`SELECT` 權限和表都沒問題**。"),
            .codeBlock(language: "bash", code: "! curl -sS -X POST 'http://example.com'"),
            .bulletItem(indent: 0, text: "**成功**：會回傳 `clientId`。"),
            .bulletItem(indent: 0, text: "**逾時或 `UNKNOWN`**：先別重送。")
        ])

        // Headings, blockquotes, dividers, ordered items, and unclosed streaming fences
        let rich = """
        ## 驗證步驟
        > 注意事項
        ---
        1. 第一步
        ```swift
        let x = 1
        """
        XCTAssertEqual(MarkdownBlockParser.parse(rich), [
            .heading(level: 2, text: "驗證步驟"),
            .blockquote(text: "注意事項"),
            .thematicBreak,
            .orderedItem(number: "1", indent: 0, text: "第一步"),
            .codeBlock(language: "swift", code: "let x = 1")
        ])
    }

    func testInteractivePromptParsingAndNonFalsePositives() {
        // 1. Claude Code AskUserQuestion (single-select with descriptions & Type something.)
        let askSingle = """
        ──────────────────────────────────────────────────────────
         ☐ 測試項目  Submit

         你想測試哪一種呈現方式？

         ❯ 1. 三個都看得到
              同時在 mini chat 顯示問題、選項和終端預覽
           2. 只看到文字
              只顯示純文字選項
           3. Type something.

         Enter to select · ↑/↓ to navigate · Esc to cancel
        """
        let singleActivity = TerminalInputInjector.parsePaneActivity(paneTail: askSingle)
        XCTAssertTrue(singleActivity.isWaitingApproval)
        let singlePrompt = singleActivity.interactivePrompt
        XCTAssertEqual(singlePrompt?.kind, .question)
        XCTAssertEqual(singlePrompt?.header, "☐ 測試項目  Submit")
        XCTAssertEqual(singlePrompt?.question, "你想測試哪一種呈現方式？")
        XCTAssertEqual(singlePrompt?.isMultiSelect, false)
        XCTAssertEqual(singlePrompt?.options.count, 3)
        XCTAssertEqual(singlePrompt?.selectedIndex, 0)
        XCTAssertEqual(singlePrompt?.options[0].label, "三個都看得到")
        XCTAssertEqual(singlePrompt?.options[0].description, "同時在 mini chat 顯示問題、選項和終端預覽")
        XCTAssertEqual(singlePrompt?.options[1].label, "只看到文字")
        XCTAssertEqual(singlePrompt?.options[2].isFreeText, true)

        // 2. Claude Code AskUserQuestion (multi-select with checkboxes)
        let askMulti = """
        ──────────────────────────────────────────────────────────
         請選擇要啟用的項目：
         ❯ 1. [x] 顯示選項卡片
           2. [ ] 顯示終端預覽
           3. [ ] Type something.

         Space to toggle · Enter to select · Esc to cancel
        """
        let multiPrompt = TerminalInputInjector.parseInteractivePrompt(paneTail: askMulti)
        XCTAssertEqual(multiPrompt?.kind, .question)
        XCTAssertEqual(multiPrompt?.isMultiSelect, true)
        XCTAssertEqual(multiPrompt?.options.count, 3)
        XCTAssertEqual(multiPrompt?.options[0].isChecked, true)
        XCTAssertEqual(multiPrompt?.options[1].isChecked, false)
        XCTAssertEqual(multiPrompt?.options[2].isFreeText, true)

        // 3. Claude Code Bash permission prompt
        let bashPerm = """
        ──────────────────────────────────────────────────────────
         Bash command

           curl -sS -X POST 'http://notify.dev.tappaysdk.com/api/v1/sms'
           Send test SMS

         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for curl commands
           3. No

         Esc to cancel · Tab to amend
        """
        let bashPrompt = TerminalInputInjector.parseInteractivePrompt(paneTail: bashPerm)
        XCTAssertEqual(bashPrompt?.kind, .permission)
        XCTAssertEqual(bashPrompt?.header, "Bash command")
        XCTAssertTrue(bashPrompt?.question.contains("curl -sS") == true)
        XCTAssertEqual(bashPrompt?.options.count, 3)
        XCTAssertEqual(bashPrompt?.options[0].label, "Yes")
        XCTAssertEqual(bashPrompt?.options[2].label, "No")

        // 4. Boxed folder trust dialog (unnumbered)
        let boxedTrust = """
        ╭──────────────────────────────────────────────╮
        │ Accessing workspace:                         │
        │ /Users/waylonhsu/Desktop/repo/test           │
        │                                              │
        │ Quick safety check: Is this a project you    │
        │ trust?                                       │
        │                                              │
        │ ❯ No, exit                                   │
        │   Yes, I trust this folder                   │
        │                                              │
        │ Enter to confirm · Esc to cancel             │
        ╰──────────────────────────────────────────────╯
        """
        let trustPrompt = TerminalInputInjector.parseInteractivePrompt(paneTail: boxedTrust)
        XCTAssertEqual(trustPrompt?.kind, .folderTrust)
        XCTAssertEqual(trustPrompt?.options.count, 2)
        XCTAssertEqual(trustPrompt?.selectedIndex, 0)
        XCTAssertEqual(trustPrompt?.options[0].label, "No, exit")
        XCTAssertEqual(trustPrompt?.options[1].label, "Yes, I trust this folder")

        // 5. Normal idle prompt & working screen MUST NOT trigger interactive prompts!
        let idlePane = """
        1. Previous summary item one
        2. Previous summary item two
        ──────────────────────────────────────────────────────────
        ❯ 
        ──────────────────────────────────────────────────────────
          ? for shortcuts
        """
        XCTAssertNil(TerminalInputInjector.parseInteractivePrompt(paneTail: idlePane))
        XCTAssertEqual(TerminalInputInjector.parsePaneActivity(paneTail: idlePane).kind, .idlePrompt)

        let workingPane = """
        ✶ Thinking… (esc to interrupt · 8s)
        ──────────────────────────────────────────────────────────
        ❯ 
        """
        XCTAssertNil(TerminalInputInjector.parseInteractivePrompt(paneTail: workingPane))
        XCTAssertTrue(TerminalInputInjector.parsePaneActivity(paneTail: workingPane).isBusy)
    }

    func testAskUserQuestionTranscriptSummary() {
        let line = #"{"type":"assistant","uuid":"u1","message":{"id":"m1","model":"claude-opus-4-6","content":[{"type":"tool_use","id":"t1","name":"AskUserQuestion","input":{"questions":[{"header":"測試","question":"你想測試哪一種？","options":[{"label":"三個都看得到"},{"label":"只看到文字"}]}]}}]}}"#
        let parsed = ChatTranscriptReader.parseClaudeTranscript(lines: [line])
        XCTAssertEqual(parsed.messages.count, 1)
        XCTAssertEqual(parsed.messages[0].role, .tool)
        XCTAssertEqual(parsed.messages[0].toolName, "AskUserQuestion")
        XCTAssertTrue(parsed.messages[0].text.contains("你想測試哪一種？"))
        XCTAssertTrue(parsed.messages[0].text.contains("三個都看得到 / 只看到文字"))
    }

    func testVirtualTerminalScreenEmulationAndPromptIntegration() {
        let screen = VirtualTerminalScreen(cols: 80, rows: 24)

        // 1. Bracketed paste + DSR cursor query + OSC 11 background query
        let replies = screen.feed("\u{1B}[?2004h\u{1B}[3;5H\u{1B}[6n\u{1B}]11;?\u{07}")
        XCTAssertTrue(screen.bracketedPasteEnabled)
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(String(decoding: replies[0], as: UTF8.self), "\u{1B}[3;5R")
        XCTAssertTrue(String(decoding: replies[1], as: UTF8.self).contains("]11;rgb:"))

        // 2. Alternate screen buffer with colored ANSI AskUserQuestion + split UTF-8 chunk
        let coloredMenu = "\u{1B}[?1049h\u{1B}[2J\u{1B}[H"
            + "\u{1B}[90m────────────────────────────────────────\u{1B}[0m\r\n"
            + " \u{1B}[1m你要測試哪個功能？\u{1B}[0m\r\n"
            + " \u{1B}[36m❯ 1. 內建終端\u{1B}[0m\r\n"
            + "   2. 傳統終端\r\n"
            + " \u{1B}[2mEnter to select · ↑/↓ to navigate · Esc to cancel\u{1B}[0m\r\n"
        let rawBytes = Array(coloredMenu.utf8)
        let splitAt = rawBytes.count / 2
        screen.feed(Data(rawBytes[0..<splitAt]))
        screen.feed(Data(rawBytes[splitAt..<rawBytes.count]))

        let rendered = screen.visibleText()
        let prompt = TerminalInputInjector.parseInteractivePrompt(paneTail: rendered)
        XCTAssertEqual(prompt?.kind, .question)
        XCTAssertEqual(prompt?.question, "你要測試哪個功能？")
        XCTAssertEqual(prompt?.options.count, 2)
        XCTAssertEqual(prompt?.options[0].label, "內建終端")
        XCTAssertEqual(prompt?.options[0].isSelected, true)
        XCTAssertEqual(prompt?.options[1].label, "傳統終端")

        // Leaving alt screen restores main buffer cleanly.
        screen.feed("\u{1B}[?1049l")
        XCTAssertFalse(screen.visibleText().contains("你要測試哪個功能"))
    }

    func testManagedPTYSpawnIOAndCleanTermination() {
        let spawned = ManagedPTYManager.shared.spawn(
            providerId: "test",
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo PTY_READY; read line; echo GOT:$line; sleep 30"],
            directoryPath: FileManager.default.temporaryDirectory.path
        )
        XCTAssertNil(spawned.errorMessage)
        guard let session = spawned.session else {
            XCTFail("Expected ManagedPTYSession to spawn")
            return
        }
        defer { ManagedPTYManager.shared.terminate(pid: session.pid, force: true) }

        XCTAssertTrue(session.isAlive)
        let deadline1 = Date().addingTimeInterval(3.0)
        while Date() < deadline1 && !session.captureVisibleScreen().contains("PTY_READY") {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(session.captureVisibleScreen().contains("PTY_READY"))

        XCTAssertNil(session.writeLiteralText("agentpet-ok"))
        XCTAssertNil(session.sendNamedKey("C-m"))

        let deadline2 = Date().addingTimeInterval(3.0)
        while Date() < deadline2 && !session.captureVisibleScreen().contains("GOT:agentpet-ok") {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(session.captureVisibleScreen().contains("GOT:agentpet-ok"))

        // Clean termination must end the child process group and unregister the session.
        XCTAssertTrue(ManagedPTYManager.shared.terminate(pid: session.pid, force: false))
        let deadline3 = Date().addingTimeInterval(2.5)
        while Date() < deadline3 && session.isAlive {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(session.isAlive)
        XCTAssertNil(ManagedPTYManager.shared.session(for: session.pid))
    }

    func testManagedPTYConcurrencyAndInstantExitSafety() {
        // 1. Exec failure must be reported synchronously via the CLOEXEC error pipe (no silent success).
        let badExec = ManagedPTYManager.shared.spawn(
            providerId: "test",
            executableURL: URL(fileURLWithPath: "/nonexistent/agentpet-binary-xyz"),
            arguments: [],
            directoryPath: FileManager.default.temporaryDirectory.path
        )
        XCTAssertNil(badExec.session)
        XCTAssertNotNil(badExec.errorMessage)

        // 2. Instant-exit child must never leave a stale entry in ManagedPTYManager (register-before-startReading).
        let instant = ManagedPTYManager.shared.spawn(
            providerId: "test",
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 0"],
            directoryPath: FileManager.default.temporaryDirectory.path
        )
        XCTAssertNil(instant.errorMessage)
        if let s = instant.session {
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline && (s.isAlive || ManagedPTYManager.shared.session(for: s.pid) != nil) {
                Thread.sleep(forTimeInterval: 0.03)
            }
            XCTAssertFalse(s.isAlive)
            XCTAssertNil(ManagedPTYManager.shared.session(for: s.pid))
        }

        // 3. Concurrent spawns + overlapping writes + terminate must stay race-free and leave zero survivors.
        let group = DispatchGroup()
        let lock = NSLock()
        var spawnedPids: [Int32] = []
        for idx in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                let res = ManagedPTYManager.shared.spawn(
                    providerId: "test",
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "echo RUN_\(idx); sleep 20"],
                    directoryPath: FileManager.default.temporaryDirectory.path
                )
                guard let s = res.session else { return }
                lock.lock(); spawnedPids.append(s.pid); lock.unlock()

                let ioGroup = DispatchGroup()
                for _ in 0..<4 {
                    ioGroup.enter()
                    DispatchQueue.global().async {
                        _ = s.writeLiteralText("ping\n")
                        _ = s.captureVisibleScreen()
                        ioGroup.leave()
                    }
                }
                ioGroup.enter()
                DispatchQueue.global().async {
                    Thread.sleep(forTimeInterval: 0.04)
                    ManagedPTYManager.shared.terminate(pid: s.pid, force: false)
                    ioGroup.leave()
                }
                ioGroup.wait()
            }
        }
        group.wait()

        let cleanupDeadline = Date().addingTimeInterval(2.5)
        while Date() < cleanupDeadline && spawnedPids.contains(where: { ManagedPTYManager.shared.session(for: $0) != nil }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(spawnedPids.count, 4)
        for pid in spawnedPids {
            XCTAssertNil(ManagedPTYManager.shared.session(for: pid))
        }
    }

    func testVirtualTerminalKittyProtocolZeroWidthAndHalfCharClear() {
        // 1. Kitty keyboard protocol (\x1b[>1u, \x1b[<u, \x1b[?u) MUST NOT reset cursor to (0, 0).
        let kittyScreen = VirtualTerminalScreen(cols: 40, rows: 10)
        kittyScreen.feed("\u{1B}[3;6Hhello")
        let before = kittyScreen.feed("\u{1B}[6n")
        XCTAssertEqual(String(decoding: before[0], as: UTF8.self), "\u{1B}[3;11R")

        kittyScreen.feed("\u{1B}[>1u\u{1B}[<u\u{1B}[?u\u{1B}[>1s")
        let after = kittyScreen.feed("\u{1B}[6n")
        XCTAssertEqual(String(decoding: after[0], as: UTF8.self), "\u{1B}[3;11R")
        kittyScreen.feed("!")
        XCTAssertTrue(kittyScreen.visibleText().contains("hello!"))

        // Standard parameterless CSI s / CSI u still saves and restores cursor position.
        kittyScreen.feed("\u{1B}[s\u{1B}[1;1HX\u{1B}[uY")
        XCTAssertTrue(kittyScreen.visibleText().contains("hello!Y"))

        // 2. Zero-width variation selector (⚠️ = U+26A0 + U+FE0F) & combining accent (e + U+0301)
        // must not advance cursorCol for zero-width scalars or corrupt subsequent column alignment.
        let widthScreen = VirtualTerminalScreen(cols: 40, rows: 6)
        widthScreen.feed("\u{26A0}\u{FE0F}OK")
        let posAfterEmoji = widthScreen.feed("\u{1B}[6n")
        // U+26A0 (width 2) + U+FE0F (width 0, skipped) + "OK" (width 2) -> col 5 (1-indexed)
        XCTAssertEqual(String(decoding: posAfterEmoji[0], as: UTF8.self), "\u{1B}[1;5R")
        XCTAssertEqual(widthScreen.visibleText(), "⚠OK")

        widthScreen.feed("\r\ne\u{0301}AB")
        let posAfterCombining = widthScreen.feed("\u{1B}[6n")
        // 'e' (1) + U+0301 (0) + "AB" (2) -> col 4 (1-indexed)
        XCTAssertEqual(String(decoding: posAfterCombining[0], as: UTF8.self), "\u{1B}[2;4R")
        XCTAssertTrue(widthScreen.visibleText().contains("eAB"))

        // 3. clearLineRange landing on the right half (wideContinuation) or left half of a CJK char
        // must clear both halves so no broken half-character remains.
        let clearRightScreen = VirtualTerminalScreen(cols: 20, rows: 4)
        clearRightScreen.feed("A中文B") // cols: A(0), 中(1-2), 文(3-4), B(5)
        // Move to col 2 (1-indexed col 3 = right half of '中') and EL 0 (clear to end of line)
        clearRightScreen.feed("\u{1B}[1;3H\u{1B}[K")
        XCTAssertEqual(clearRightScreen.visibleText(), "A")

        let clearLeftScreen = VirtualTerminalScreen(cols: 20, rows: 4)
        clearLeftScreen.feed("A中文B") // cols: A(0), 中(1-2), 文(3-4), B(5)
        // Move to col 1 (1-indexed col 2 = left half of '中') and ECH 1 (clear 1 cell -> endCol lands on wideContinuation at col 2)
        clearLeftScreen.feed("\u{1B}[1;2H\u{1B}[1X")
        XCTAssertEqual(clearLeftScreen.visibleText(), "A  文B")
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

    func testLoginScreenDetectionAndNonFalsePositives() {
        let claudeLoginMenu = """
        Welcome to Claude Code!
        Select login method:
        ❯ 1. Claude account with subscription
          2. Anthropic Console account
        Enter to select · ↑/↓ to navigate
        """
        let menuActivity = TerminalInputInjector.parsePaneActivity(paneTail: claudeLoginMenu)
        XCTAssertTrue(menuActivity.needsLogin)

        let oauthUrlScreen = """
        Browser didn't open? Open this URL in your browser to sign in:
        https://claude.ai/oauth/authorize?code=123
        Paste code here if prompted:
        """
        let oauthActivity = TerminalInputInjector.parsePaneActivity(paneTail: oauthUrlScreen)
        XCTAssertTrue(oauthActivity.needsLogin)

        let normalChatMentioningSignIn = """
        Implemented the sign in endpoint and OAuth flow.
        ────────────────────────────────────────
        ❯ 
        ────────────────────────────────────────
          ? for shortcuts
        """
        let idleActivity = TerminalInputInjector.parsePaneActivity(paneTail: normalChatMentioningSignIn)
        XCTAssertFalse(idleActivity.needsLogin)
        XCTAssertEqual(idleActivity.kind, .idlePrompt)
    }

    // MARK: - Multi-Agent Control Plane (Phase 1) Tests

    private func sendLocalHTTPRequest(
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 10.0
    ) throws -> (statusCode: Int, body: Data) {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let body {
            req.httpBody = body
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        final class ResultBox: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }

        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 2.0)

        if let error = box.error { throw error }
        let httpResp = try XCTUnwrap(box.response as? HTTPURLResponse)
        return (httpResp.statusCode, box.data ?? Data())
    }

    func testControlServerAuthTokenPermissionsAndHealthCompatibility() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-ctrl-auth-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let tokenPath = tempDir.appendingPathComponent("control.token").path
        let sampleAgent = AgentInstance(
            pid: 42424,
            providerId: "claude",
            cliDisplayName: "Claude Code",
            theme: .claude,
            cwd: "/Users/demo/Workspace/AgentPet",
            projectLabel: "AgentPet",
            state: .working,
            statusDetail: "Editing HookServer.swift",
            statusSource: "claude-log",
            lastActivity: Date()
        )

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [sampleAgent] },
                isManagedPTY: { $0 == 42424 },
                isProcessAlive: { $0 == 42424 }
            )
        )
        let server = LocalHookServer(
            socketPath: "",
            httpPort: 0,
            controlService: control,
            controlTokenPath: tokenPath,
            bindEphemeralHTTPPort: true,
            onEvent: { _ in }
        )
        server.start()
        defer { server.stop() }

        let port = server.boundHTTPPort
        XCTAssertGreaterThan(port, 0)

        // Token file must exist with 0600 permissions and 64-char hex contents.
        let token = try XCTUnwrap(ControlTokenStore.readToken(from: tokenPath))
        XCTAssertEqual(token.count, 64)
        XCTAssertEqual(token, server.activeControlToken)
        let attrs = try fm.attributesOfItem(atPath: tokenPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // 1. GET /health remains unauthenticated.
        let health = try sendLocalHTTPRequest(port: port, method: "GET", path: "/health")
        XCTAssertEqual(health.statusCode, 200)

        // 2. GET /agents without Authorization header -> 401.
        let noAuth = try sendLocalHTTPRequest(port: port, method: "GET", path: "/agents")
        XCTAssertEqual(noAuth.statusCode, 401)

        // 3. GET /agents with wrong Bearer token -> 401.
        let badAuth = try sendLocalHTTPRequest(
            port: port,
            method: "GET",
            path: "/agents",
            headers: ["Authorization": "Bearer wrong-token-value"]
        )
        XCTAssertEqual(badAuth.statusCode, 401)

        // 4. GET /agents with valid Bearer token -> 200 with expected JSON schema.
        let okAuth = try sendLocalHTTPRequest(
            port: port,
            method: "GET",
            path: "/agents",
            headers: ["Authorization": "Bearer \(token)"]
        )
        XCTAssertEqual(okAuth.statusCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: okAuth.body) as? [String: Any])
        XCTAssertEqual(json["ok"] as? Bool, true)
        let agents = try XCTUnwrap(json["agents"] as? [[String: Any]])
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents[0]["pid"] as? Int, 42424)
        XCTAssertEqual(agents[0]["providerId"] as? String, "claude")
        XCTAssertEqual(agents[0]["projectLabel"] as? String, "AgentPet")
        XCTAssertEqual(agents[0]["state"] as? String, "working")
        XCTAssertEqual(agents[0]["isManagedPTY"] as? Bool, true)
        XCTAssertEqual(agents[0]["isWaitingApproval"] as? Bool, false)
        XCTAssertNotNil(agents[0]["lastActivity"] as? String)

        // 5. Stopping the server cleans up the token file.
        server.stop()
        XCTAssertFalse(fm.fileExists(atPath: tokenPath))
    }

    func testControlServerDeleteRefusesUnmanagedExternalPid() throws {
        final class TerminateTracker: @unchecked Sendable {
            private let lock = NSLock()
            var terminatedPids: [Int32] = []
            func record(_ pid: Int32) {
                lock.lock(); terminatedPids.append(pid); lock.unlock()
            }
        }

        let tracker = TerminateTracker()
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                isManagedPTY: { $0 == 77777 },
                terminateManagedPTY: { pid, _ in
                    tracker.record(pid)
                    return true
                }
            )
        )
        let server = LocalHookServer(
            socketPath: "",
            httpPort: 0,
            controlService: control,
            controlTokenPath: nil,
            controlToken: "test-delete-token",
            bindEphemeralHTTPPort: true,
            onEvent: { _ in }
        )
        server.start()
        defer { server.stop() }

        let auth = ["Authorization": "Bearer test-delete-token"]

        // External unmanaged PID -> 403 Forbidden, terminate MUST NOT be called.
        let externalRes = try sendLocalHTTPRequest(port: server.boundHTTPPort, method: "DELETE", path: "/agents/88888", headers: auth)
        XCTAssertEqual(externalRes.statusCode, 403)
        XCTAssertTrue(tracker.terminatedPids.isEmpty)

        // AgentPet-managed PTY PID -> 200 OK, terminate called once.
        let managedRes = try sendLocalHTTPRequest(port: server.boundHTTPPort, method: "DELETE", path: "/agents/77777", headers: auth)
        XCTAssertEqual(managedRes.statusCode, 200)
        XCTAssertEqual(tracker.terminatedPids, [77777])
    }

    func testControlServerWaitReturnsEarlyOnIdleAndExit() throws {
        final class MutableAgentStore: @unchecked Sendable {
            private let lock = NSLock()
            var agents: [AgentInstance] = []
            var alivePids: Set<Int32> = []
            var screens: [Int32: String] = [:]

            func getAgents() -> [AgentInstance] { lock.lock(); defer { lock.unlock() }; return agents }
            func setAgents(_ list: [AgentInstance]) { lock.lock(); agents = list; lock.unlock() }
            func isAlive(_ pid: Int32) -> Bool { lock.lock(); defer { lock.unlock() }; return alivePids.contains(pid) }
            func setAlive(_ pids: Set<Int32>) { lock.lock(); alivePids = pids; lock.unlock() }
            func screen(for pid: Int32) -> String? { lock.lock(); defer { lock.unlock() }; return screens[pid] }
            func setScreen(_ text: String?, for pid: Int32) { lock.lock(); screens[pid] = text; lock.unlock() }
        }

        let store = MutableAgentStore()
        let workerPid: Int32 = 51001
        let workingAgent = AgentInstance(
            pid: workerPid,
            providerId: "codex",
            cliDisplayName: "Codex CLI",
            theme: .codex,
            cwd: "/Users/demo/repo",
            projectLabel: "repo",
            state: .working,
            statusDetail: "Running tests",
            statusSource: "codex-log",
            lastActivity: Date()
        )
        store.setAgents([workingAgent])
        store.setAlive([workerPid])

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { store.getAgents() },
                isManagedPTY: { store.isAlive($0) },
                captureVisibleScreen: { store.screen(for: $0) },
                loadHistory: { _, _ in
                    ChatSessionHistory(
                        sessionId: "sess-1",
                        transcriptPath: nil,
                        messages: [ChatMessage(role: .assistant, text: "All unit tests passed.")]
                    )
                },
                isProcessAlive: { store.isAlive($0) }
            ),
            configuration: .init(waitPollIntervalSeconds: 0.1)
        )
        let server = LocalHookServer(
            socketPath: "",
            httpPort: 0,
            controlService: control,
            controlTokenPath: nil,
            controlToken: "test-wait-token",
            bindEphemeralHTTPPort: true,
            onEvent: { _ in }
        )
        server.start()
        defer { server.stop() }

        let auth = ["Authorization": "Bearer test-wait-token"]

        // 1. Transition working -> idle after 0.25s must return well before the 10s timeout.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            var done = workingAgent
            done.state = .idle
            done.statusDetail = "回合完成"
            store.setAgents([done])
        }

        let startIdle = Date()
        let waitBody = try JSONSerialization.data(withJSONObject: [
            "pids": [Int(workerPid)],
            "timeoutSeconds": 10,
            "mode": "any"
        ] as [String: Any])
        let idleRes = try sendLocalHTTPRequest(
            port: server.boundHTTPPort,
            method: "POST",
            path: "/agents/wait",
            headers: auth,
            body: waitBody
        )
        let idleElapsed = Date().timeIntervalSince(startIdle)
        XCTAssertEqual(idleRes.statusCode, 200)
        XCTAssertLessThan(idleElapsed, 3.0)

        let idleJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: idleRes.body) as? [String: Any])
        XCTAssertEqual(idleJSON["timedOut"] as? Bool, false)
        let idleResults = try XCTUnwrap(idleJSON["results"] as? [[String: Any]])
        XCTAssertEqual(idleResults.first?["reason"] as? String, "completed")
        XCTAssertEqual(idleResults.first?["state"] as? String, "idle")
        XCTAssertEqual(idleResults.first?["lastAssistantMessage"] as? String, "All unit tests passed.")

        // 2. Process exit after 0.25s via POST /agents/{pid}/wait must return early with reason="exited".
        store.setAgents([workingAgent])
        store.setAlive([workerPid])
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            store.setAgents([])
            store.setAlive([])
        }

        let startExit = Date()
        let exitBody = try JSONSerialization.data(withJSONObject: ["timeoutSeconds": 10])
        let exitRes = try sendLocalHTTPRequest(
            port: server.boundHTTPPort,
            method: "POST",
            path: "/agents/\(workerPid)/wait",
            headers: auth,
            body: exitBody
        )
        let exitElapsed = Date().timeIntervalSince(startExit)
        XCTAssertEqual(exitRes.statusCode, 200)
        XCTAssertLessThan(exitElapsed, 3.0)

        let exitJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: exitRes.body) as? [String: Any])
        XCTAssertEqual(exitJSON["timedOut"] as? Bool, false)
        let exitResults = try XCTUnwrap(exitJSON["results"] as? [[String: Any]])
        XCTAssertEqual(exitResults.first?["reason"] as? String, "exited")
        XCTAssertEqual(exitResults.first?["state"] as? String, "exited")

        // 3. Approval prompt appearing on PTY screen returns waiting_approval immediately (Human-in-the-Loop).
        store.setAgents([workingAgent])
        store.setAlive([workerPid])
        store.setScreen("""
            Bash command
            rm -rf /tmp/demo
            Do you want to proceed?
            ❯ 1. Yes, allow once
              2. No, cancel
            Enter to confirm · Esc to cancel
            """, for: workerPid)

        let approvalRes = try sendLocalHTTPRequest(
            port: server.boundHTTPPort,
            method: "POST",
            path: "/agents/wait",
            headers: auth,
            body: waitBody
        )
        XCTAssertEqual(approvalRes.statusCode, 200)
        let approvalJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: approvalRes.body) as? [String: Any])
        let approvalResults = try XCTUnwrap(approvalJSON["results"] as? [[String: Any]])
        XCTAssertEqual(approvalResults.first?["reason"] as? String, "waiting_approval")
        XCTAssertEqual(approvalResults.first?["isWaitingApproval"] as? Bool, true)
    }

    func testControlServerSpawnSafetySendGuardsAndLargeOutputWriteAll() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-ctrl-misc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        final class SendCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func inc() { lock.lock(); count += 1; lock.unlock() }
        }
        let sendCounter = SendCounter()

        let trustScreen = """
        Do you trust the files in this folder?
        ❯ 1. Yes, I trust this folder
          2. No, exit
        Enter to confirm
        """

        // 1. Spawn returns 429 when maxWorkersPerManager (6) is reached for the calling manager.
        let managerPid: Int32 = 50001
        let sixSessions = (0..<6).map { idx in
            ManagedSessionSummary(
                pid: Int32(60000 + idx),
                sessionId: "ap-pty-\(60000 + idx)",
                providerId: "claude",
                directoryPath: tempDir.path,
                ownerPid: managerPid
            )
        }
        let cappedControl = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                activeManagedSessions: { sixSessions }
            )
        )
        let spawnBody = try JSONSerialization.data(withJSONObject: [
            "providerId": "claude",
            "directoryPath": tempDir.path
        ])
        let cappedRes = cappedControl.handle(
            request: .init(
                method: "POST",
                path: "/agents/spawn",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: spawnBody
            )
        )
        XCTAssertEqual(cappedRes.statusCode, 429)

        // 2. Spawn with initialPrompt pauses cleanly with waiting_approval on folderTrust without sending prompt.
        let trustControl = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                activeManagedSessions: { [] },
                isManagedPTY: { $0 == 61001 },
                captureVisibleScreen: { $0 == 61001 ? trustScreen : nil },
                sendText: { _, _ in sendCounter.inc(); return nil },
                launchAgent: { _ in AgentLaunchResult(success: true, sessionName: "ap-pty-61001", launchedPid: 61001) },
                isProcessAlive: { $0 == 61001 }
            ),
            configuration: .init(spawnReadyTimeoutSeconds: 1.0, spawnPollIntervalSeconds: 0.05)
        )
        let spawnWithPromptBody = try JSONSerialization.data(withJSONObject: [
            "providerId": "claude",
            "directoryPath": tempDir.path,
            "initialPrompt": "Run swift test"
        ])
        let trustRes = trustControl.handle(
            request: .init(method: "POST", path: "/agents/spawn", body: spawnWithPromptBody)
        )
        XCTAssertEqual(trustRes.statusCode, 200)
        let trustJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: trustRes.body) as? [String: Any])
        XCTAssertEqual(trustJSON["state"] as? String, "waiting_approval")
        XCTAssertEqual(trustJSON["promptSent"] as? Bool, false)
        XCTAssertEqual(sendCounter.count, 0)

        // 3. Send blocks self-send (callerPid ancestor) and blocks send while waiting_approval.
        let selfSendRes = trustControl.handle(
            request: .init(
                method: "POST",
                path: "/agents/61001/send",
                headers: ["x-agentpet-caller-pid": "61001"],
                body: try JSONSerialization.data(withJSONObject: ["text": "hello"])
            )
        )
        XCTAssertEqual(selfSendRes.statusCode, 403)

        let approvalSendRes = trustControl.handle(
            request: .init(
                method: "POST",
                path: "/agents/61001/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "1"])
            )
        )
        XCTAssertEqual(approvalSendRes.statusCode, 409)
        XCTAssertEqual(sendCounter.count, 0)

        // 4. GET /agents/{pid}/output streams >150KB response over real TCP socket (verifies writeAll loop & query parsing).
        let hugeText = String(repeating: "A", count: 160_000)
        let outputAgent = AgentInstance(
            pid: 62001,
            providerId: "claude",
            cliDisplayName: "Claude Code",
            theme: .claude,
            cwd: tempDir.path,
            projectLabel: tempDir.lastPathComponent,
            state: .idle,
            statusDetail: "Idle",
            statusSource: "claude-log",
            lastActivity: Date()
        )
        let largeControl = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [outputAgent] },
                isManagedPTY: { $0 == 62001 },
                captureVisibleScreen: { _ in "❯ " },
                loadHistory: { _, limit in
                    let count = max(limit, 5)
                    let msgs = (0..<count).map { idx in
                        ChatMessage(role: .assistant, text: idx == count - 1 ? hugeText : "msg-\(idx)")
                    }
                    return ChatSessionHistory(sessionId: "sess-big", transcriptPath: nil, messages: msgs, currentModel: "sonnet")
                }
            )
        )
        let server = LocalHookServer(
            socketPath: "",
            httpPort: 0,
            controlService: largeControl,
            controlTokenPath: nil,
            controlToken: "test-large-token",
            bindEphemeralHTTPPort: true,
            onEvent: { _ in }
        )
        server.start()
        defer { server.stop() }

        let outRes = try sendLocalHTTPRequest(
            port: server.boundHTTPPort,
            method: "GET",
            path: "/agents/62001/output?limit=2&includeScreen=true",
            headers: ["Authorization": "Bearer test-large-token"]
        )
        XCTAssertEqual(outRes.statusCode, 200)
        XCTAssertGreaterThan(outRes.body.count, 150_000)
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: outRes.body) as? [String: Any])
        let msgs = try XCTUnwrap(outJSON["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs.count, 2)
        XCTAssertEqual(outJSON["screen"] as? String, "❯ ")
    }

    func testControlServerPerManagerQuotaManualUnlimitedAndCrossManagerDeleteProtection() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-ctrl-quota-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        final class SessionRegistryBox: @unchecked Sendable {
            private let lock = NSLock()
            var sessions: [ManagedSessionSummary] = []
            var nextPid: Int32 = 71000
            var terminatedPids: [Int32] = []

            func snapshot() -> [ManagedSessionSummary] {
                lock.lock(); defer { lock.unlock() }; return sessions
            }

            func isManaged(_ pid: Int32) -> Bool {
                lock.lock(); defer { lock.unlock() }; return sessions.contains { $0.pid == pid }
            }

            func spawn(request: AgentLaunchRequest) -> AgentLaunchResult {
                lock.lock()
                defer { lock.unlock() }
                let pid = nextPid
                nextPid += 1
                let sid = "ap-pty-\(pid)"
                sessions.append(
                    ManagedSessionSummary(
                        pid: pid,
                        sessionId: sid,
                        providerId: request.providerId,
                        directoryPath: request.directoryPath,
                        ownerPid: request.ownerPid
                    )
                )
                return AgentLaunchResult(success: true, sessionName: sid, launchedPid: pid)
            }

            func terminate(_ pid: Int32) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                terminatedPids.append(pid)
                let before = sessions.count
                sessions.removeAll { $0.pid == pid }
                return sessions.count < before
            }

            func getTerminated() -> [Int32] {
                lock.lock(); defer { lock.unlock() }; return terminatedPids
            }
        }

        let managerAPid: Int32 = 10001
        let managerAMcpPid: Int32 = 10100
        let managerBPid: Int32 = 20002
        let managerBMcpPid: Int32 = 20200

        let managerAAgent = AgentInstance(
            pid: managerAPid,
            providerId: "claude",
            cliDisplayName: "Claude Code",
            theme: .claude,
            cwd: tempDir.path,
            projectLabel: "manager-a",
            state: .working,
            statusDetail: "Coordinating",
            statusSource: "claude-log",
            lastActivity: Date()
        )
        let managerBAgent = AgentInstance(
            pid: managerBPid,
            providerId: "codex",
            cliDisplayName: "Codex CLI",
            theme: .codex,
            cwd: tempDir.path,
            projectLabel: "manager-b",
            state: .working,
            statusDetail: "Coordinating",
            statusSource: "codex-log",
            lastActivity: Date()
        )

        let registry = SessionRegistryBox()

        // Seed 10 manually launched UI agents (ownerPid == nil) — must NEVER count toward any manager's 6-worker quota.
        for idx in 0..<10 {
            _ = registry.spawn(
                request: AgentLaunchRequest(
                    providerId: "claude",
                    directoryPath: tempDir.path,
                    mode: .backgroundBuiltIn,
                    ownerPid: nil
                )
            )
            XCTAssertEqual(registry.snapshot().count, idx + 1)
        }
        let manualSessionPid = try XCTUnwrap(registry.snapshot().first?.pid)

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [managerAAgent, managerBAgent] },
                activeManagedSessions: { registry.snapshot() },
                isManagedPTY: { registry.isManaged($0) },
                launchAgent: { registry.spawn(request: $0) },
                terminateManagedPTY: { pid, _ in registry.terminate(pid) },
                isProcessAlive: { registry.isManaged($0) || $0 == managerAPid || $0 == managerBPid },
                resolveAncestors: { caller in
                    if caller == managerAMcpPid { return [10050, managerAPid] }
                    if caller == managerBMcpPid { return [managerBPid] }
                    return []
                }
            )
        )

        // Verify resolveManagerPid walks ancestor chain to live manager agent and falls back to callerPid otherwise.
        XCTAssertEqual(control.resolveManagerPid(for: managerAMcpPid), managerAPid)
        XCTAssertEqual(control.resolveManagerPid(for: managerBMcpPid), managerBPid)
        XCTAssertEqual(control.resolveManagerPid(for: 33333), 33333)

        let spawnBody = try JSONSerialization.data(withJSONObject: [
            "providerId": "codex",
            "directoryPath": tempDir.path
        ])

        // 1. Even with 10 manual agents (ownerPid == nil), Manager A can spawn all 6 workers; 7th returns 429.
        var managerAWorkers: [Int32] = []
        for _ in 0..<6 {
            let res = control.handle(
                request: .init(
                    method: "POST",
                    path: "/agents/spawn",
                    headers: ["x-agentpet-caller-pid": "\(managerAMcpPid)"],
                    body: spawnBody
                )
            )
            XCTAssertEqual(res.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: res.body) as? [String: Any])
            XCTAssertEqual(json["ownerPid"] as? Int, Int(managerAPid))
            let pid = Int32(try XCTUnwrap(json["pid"] as? Int))
            managerAWorkers.append(pid)
        }
        let managerA7th = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/spawn",
                headers: ["x-agentpet-caller-pid": "\(managerAMcpPid)"],
                body: spawnBody
            )
        )
        XCTAssertEqual(managerA7th.statusCode, 429)

        // 2. Manager B has an independent 6-worker quota and can spawn all 6 workers while Manager A is at capacity.
        var managerBWorkers: [Int32] = []
        for _ in 0..<6 {
            let res = control.handle(
                request: .init(
                    method: "POST",
                    path: "/agents/spawn",
                    headers: ["x-agentpet-caller-pid": "\(managerBMcpPid)"],
                    body: spawnBody
                )
            )
            XCTAssertEqual(res.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: res.body) as? [String: Any])
            XCTAssertEqual(json["ownerPid"] as? Int, Int(managerBPid))
            let pid = Int32(try XCTUnwrap(json["pid"] as? Int))
            managerBWorkers.append(pid)
        }
        let managerB7th = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/spawn",
                headers: ["x-agentpet-caller-pid": "\(managerBMcpPid)"],
                body: spawnBody
            )
        )
        XCTAssertEqual(managerB7th.statusCode, 429)

        // 3. GET /agents includes ownerPid for workers and omits/nil for manual sessions.
        let listRes = control.handle(request: .init(method: "GET", path: "/agents", body: Data()))
        XCTAssertEqual(listRes.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listRes.body) as? [String: Any])
        let listedAgents = try XCTUnwrap(listJSON["agents"] as? [[String: Any]])
        let firstWorkerA = try XCTUnwrap(listedAgents.first { ($0["pid"] as? Int) == Int(managerAWorkers[0]) })
        XCTAssertEqual(firstWorkerA["ownerPid"] as? Int, Int(managerAPid))
        let manualEntry = try XCTUnwrap(listedAgents.first { ($0["pid"] as? Int) == Int(manualSessionPid) })
        XCTAssertNil(manualEntry["ownerPid"])

        // 4. Manager A cannot DELETE Manager B's worker or a manually launched session (ownerPid == nil) -> 403.
        let crossManagerDelete = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(managerBWorkers[0])",
                headers: ["x-agentpet-caller-pid": "\(managerAMcpPid)"],
                body: Data()
            )
        )
        XCTAssertEqual(crossManagerDelete.statusCode, 403)

        let manualDelete = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(manualSessionPid)",
                headers: ["x-agentpet-caller-pid": "\(managerAMcpPid)"],
                body: Data()
            )
        )
        XCTAssertEqual(manualDelete.statusCode, 403)
        XCTAssertTrue(registry.getTerminated().isEmpty)

        // 5. Manager A CAN DELETE its own worker -> 200, freeing a slot to spawn another worker.
        let ownDelete = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(managerAWorkers[0])",
                headers: ["x-agentpet-caller-pid": "\(managerAMcpPid)"],
                body: Data()
            )
        )
        XCTAssertEqual(ownDelete.statusCode, 200)
        XCTAssertEqual(registry.getTerminated(), [managerAWorkers[0]])

        let managerAReplace = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/spawn",
                headers: ["x-agentpet-caller-pid": "\(managerAMcpPid)"],
                body: spawnBody
            )
        )
        XCTAssertEqual(managerAReplace.statusCode, 200)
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

        // Verify managed launch arguments include `--session-id <uuid>` for Claude.
        XCTAssertEqual(
            AgentLauncher.buildManagedLaunchArguments(providerId: "claude", model: "sonnet", cliSessionId: workerUUID),
            ["--model", "sonnet", "--session-id", workerUUID]
        )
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

    func testControlServerReadOutputReconcilesLiveStateAndDeleteEvictsImmediately() throws {
        let managerPid: Int32 = 10001
        let workerPid: Int32 = 75001
        let workerUUID = "33333333-3333-4333-8333-333333333333"

        final class CapturedArgsBox: @unchecked Sendable {
            private let lock = NSLock()
            var launchArgs: String?
            var removedPids: [Int32] = []
            func setArgs(_ args: String) { lock.lock(); launchArgs = args; lock.unlock() }
            func getArgs() -> String? { lock.lock(); defer { lock.unlock() }; return launchArgs }
            func recordRemoved(_ pid: Int32) { lock.lock(); removedPids.append(pid); lock.unlock() }
            func getRemoved() -> [Int32] { lock.lock(); defer { lock.unlock() }; return removedPids }
        }

        let captured = CapturedArgsBox()
        let staleWorkingAgent = AgentInstance(
            pid: workerPid,
            providerId: "claude",
            cliDisplayName: "Claude Code",
            theme: .claude,
            cwd: "/Users/demo/Workspace/AgentPet-Orchestrator",
            projectLabel: "AgentPet-Orchestrator",
            state: .working,
            statusDetail: "Stale working state",
            statusSource: "claude-log",
            lastActivity: Date(),
            launchArgs: "claude"
        )
        let sessionSummary = ManagedSessionSummary(
            pid: workerPid,
            sessionId: "ap-pty-\(workerPid)",
            providerId: "claude",
            directoryPath: "/Users/demo/Workspace/AgentPet-Orchestrator",
            ownerPid: managerPid,
            cliSessionId: workerUUID
        )

        let control = AgentControlService(
            dependencies: .init(
                // Intentionally keep returning staleWorkingAgent even after DELETE to verify immediate eviction.
                listMonitorAgents: { [staleWorkingAgent] },
                onAgentTerminated: { captured.recordRemoved($0) },
                activeManagedSessions: { [sessionSummary] },
                isManagedPTY: { $0 == workerPid },
                captureVisibleScreen: { $0 == workerPid ? "Done!\n❯ \n" : nil },
                terminateManagedPTY: { pid, _ in pid == workerPid },
                loadHistory: { agent, _ in
                    captured.setArgs(agent.launchArgs)
                    return ChatSessionHistory(
                        sessionId: nil,
                        transcriptPath: nil,
                        messages: [ChatMessage(role: .assistant, text: "SEND-OK")]
                    )
                }
            )
        )

        // 1. GET /agents/{pid}/output enriches launchArgs with `--session-id` and reconciles state to "idle" from live screen.
        let outRes = control.handle(
            request: .init(
                method: "GET",
                path: "/agents/\(workerPid)/output",
                queryItems: ["limit": "10", "includeScreen": "true"],
                body: Data()
            )
        )
        XCTAssertEqual(outRes.statusCode, 200)
        XCTAssertTrue((captured.getArgs() ?? "").contains("--session-id \(workerUUID)"))
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: outRes.body) as? [String: Any])
        XCTAssertEqual(outJSON["state"] as? String, "idle")
        XCTAssertEqual(outJSON["sessionId"] as? String, workerUUID)

        // 2. After DELETE /agents/{pid}, GET /agents immediately excludes the terminated worker even before next monitor scan.
        let delRes = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(workerPid)",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: Data()
            )
        )
        XCTAssertEqual(delRes.statusCode, 200)
        XCTAssertEqual(captured.getRemoved(), [workerPid])

        let listAfterDelete = control.handle(request: .init(method: "GET", path: "/agents", body: Data()))
        XCTAssertEqual(listAfterDelete.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listAfterDelete.body) as? [String: Any])
        let agentsAfterDelete = try XCTUnwrap(listJSON["agents"] as? [[String: Any]])
        XCTAssertFalse(agentsAfterDelete.contains { ($0["pid"] as? Int) == Int(workerPid) })
    }

    func testSlashCommandUsageBlockAndModalOverlayFallback() throws {
        // 1. Full-screen TUI modal slash commands like `/usage` are blocked, while `/skill` & `/skills` remain allowed.
        for cmd in ["/usage", "/stats", "/cost", "/context", "/plugins", "/rewind", "/USAGE"] {
            XCTAssertEqual(SlashCommandGuard.evaluate(cmd), .blockInteractiveTUI(command: cmd.lowercased()))
        }
        XCTAssertEqual(SlashCommandGuard.evaluate("/skill"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("/skills"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("/clear"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("/compact"), .allow)

        // 2. Control API `POST /agents/{pid}/send` rejects `/usage` with 400 while allowing `/skill`.
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                activeManagedSessions: {
                    [ManagedSessionSummary(pid: 76001, sessionId: "ap-pty-76001", providerId: "claude", directoryPath: "/tmp")]
                },
                isManagedPTY: { $0 == 76001 },
                sendText: { _, _ in nil }
            )
        )
        let usageRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/76001/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "/usage"])
            )
        )
        XCTAssertEqual(usageRes.statusCode, 400)

        let skillRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/76001/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "/skill"])
            )
        )
        XCTAssertEqual(skillRes.statusCode, 200)

        // 3. Defense-in-depth: any 0-option TUI modal overlay (`Esc to close` / `Tab to cycle`) is surfaced
        //    as a `.genericMenu` prompt so AgentChatView shows its text + an Esc close button instead of wedging.
        let usageModalScreen = """
        Settings:  Status   Config   Usage
        ───────────────────────────────────────
        Current session   ████░░░░░░  40% used
        Resets in 2h 15m
        Tab to cycle · Esc to close
        """
        let modalPrompt = try XCTUnwrap(TerminalInputInjector.parseInteractivePrompt(paneTail: usageModalScreen))
        XCTAssertEqual(modalPrompt.kind, .genericMenu)
        XCTAssertTrue(modalPrompt.options.isEmpty)
        XCTAssertTrue(modalPrompt.question.contains("Current session"))
        XCTAssertEqual(modalPrompt.footerHint, "Tab to cycle · Esc to close")

        let modalActivity = TerminalInputInjector.parsePaneActivity(paneTail: usageModalScreen)
        XCTAssertTrue(modalActivity.isWaitingApproval)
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

    func testManagedPTYTerminateReapsZombieAndKillsSeparateProcessGroupDescendants() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-pty-kill-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        func verifyTermination(force: Bool, trapTerm: Bool) throws {
            let pidFile = tempDir.appendingPathComponent("grandchild-\(force ? "force" : "term").pid")
            let trapPrefix = trapTerm ? "trap '' TERM; " : ""
            // `zsh -m` enables job control so background `sleep 30` runs in its own separate process group.
            let script = "\(trapPrefix)/bin/sleep 30 & echo $! > '\(pidFile.path)'; wait"
            let spawned = ManagedPTYManager.shared.spawn(
                providerId: "test",
                executableURL: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-m", "-c", script],
                directoryPath: tempDir.path
            )
            XCTAssertNil(spawned.errorMessage)
            let session = try XCTUnwrap(spawned.session)

            // Wait up to 2s for the grandchild PID file to appear.
            var grandchildPid: Int32 = 0
            let waitPidDeadline = Date().addingTimeInterval(2.0)
            while Date() < waitPidDeadline {
                if let raw = try? String(contentsOf: pidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   let parsed = Int32(raw), parsed > 1 {
                    grandchildPid = parsed
                    break
                }
                Thread.sleep(forTimeInterval: 0.03)
            }
            XCTAssertGreaterThan(grandchildPid, 1, "Expected grandchild sleep process to start")
            XCTAssertEqual(Darwin.kill(grandchildPid, 0), 0, "Grandchild should be alive before terminate")

            let ok = ManagedPTYManager.shared.terminate(
                pid: session.pid,
                force: force,
                waitForExitTimeout: force ? 2.0 : 3.0
            )
            XCTAssertTrue(ok)

            // Leader PID must already be exited AND reaped (kill(pid, 0) returns -1/ESRCH; zombies return 0).
            let leaderAlive = Darwin.kill(session.pid, 0) == 0
            XCTAssertFalse(leaderAlive, "Leader PID \(session.pid) must be reaped with zero zombie (force=\(force))")

            // Grandchild in separate process group must also be gone (allow brief kernel teardown up to 0.6s).
            let gcDeadline = Date().addingTimeInterval(0.6)
            while Date() < gcDeadline && Darwin.kill(grandchildPid, 0) == 0 {
                Thread.sleep(forTimeInterval: 0.03)
            }
            let grandchildAlive = Darwin.kill(grandchildPid, 0) == 0
            if grandchildAlive {
                _ = Darwin.kill(grandchildPid, SIGKILL)
            }
            XCTAssertFalse(grandchildAlive, "Grandchild PID \(grandchildPid) must not remain as an orphan (force=\(force))")
        }

        try verifyTermination(force: true, trapTerm: false)
        try verifyTermination(force: false, trapTerm: true)
    }

    func testControlServerWaitingApprovalStateConsistentAcrossAllEndpoints() throws {
        let workerPid: Int32 = 78001
        let approvalScreen = """
        Bash command
        rm -rf /tmp/demo
        Do you want to proceed?
        ❯ 1. Yes, allow once
          2. No, cancel
        Enter to confirm · Esc to cancel
        """
        let agent = AgentInstance(
            pid: workerPid,
            providerId: "claude",
            cliDisplayName: "Claude Code",
            theme: .claude,
            cwd: "/Users/demo/repo",
            projectLabel: "repo",
            state: .waiting,
            statusDetail: "等待確認",
            statusSource: "claude-log",
            lastActivity: Date()
        )
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [agent] },
                isManagedPTY: { $0 == workerPid },
                captureVisibleScreen: { $0 == workerPid ? approvalScreen : nil },
                isProcessAlive: { $0 == workerPid }
            )
        )

        let listRes = control.handle(request: .init(method: "GET", path: "/agents", body: Data()))
        XCTAssertEqual(listRes.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listRes.body) as? [String: Any])
        let listed = try XCTUnwrap(listJSON["agents"] as? [[String: Any]])
        XCTAssertEqual(listed.first?["state"] as? String, "waiting_approval")
        XCTAssertEqual(listed.first?["isWaitingApproval"] as? Bool, true)

        let outRes = control.handle(request: .init(method: "GET", path: "/agents/\(workerPid)/output", body: Data()))
        XCTAssertEqual(outRes.statusCode, 200)
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: outRes.body) as? [String: Any])
        XCTAssertEqual(outJSON["state"] as? String, "waiting_approval")

        let waitRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/wait",
                body: try JSONSerialization.data(withJSONObject: ["pids": [Int(workerPid)], "timeoutSeconds": 5] as [String: Any])
            )
        )
        XCTAssertEqual(waitRes.statusCode, 200)
        let waitJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: waitRes.body) as? [String: Any])
        let waitResults = try XCTUnwrap(waitJSON["results"] as? [[String: Any]])
        XCTAssertEqual(waitResults.first?["state"] as? String, "waiting_approval")
        XCTAssertEqual(waitResults.first?["reason"] as? String, "waiting_approval")
    }

    func testSlashCommandGuardRoutesResumeAndLauncherBuildsResumeArgs() throws {
        // 1. SlashCommandGuard routes /resume and /resume <id> cleanly without blocking or raw PTY passthrough.
        XCTAssertEqual(SlashCommandGuard.evaluate("/resume"), .routeToSessionResume(sessionId: nil))
        XCTAssertEqual(SlashCommandGuard.evaluate("/resume abc-123"), .routeToSessionResume(sessionId: "abc-123"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/RESUME   xyz-999 "), .routeToSessionResume(sessionId: "xyz-999"))

        // 2. AgentLauncher builds provider-specific resume arguments without attaching `--session-id`.
        XCTAssertEqual(
            AgentLauncher.buildManagedLaunchArguments(
                providerId: "claude",
                model: "sonnet",
                cliSessionId: "should-not-be-used",
                resumeSessionId: "sess-1111"
            ),
            ["--resume", "sess-1111", "--model", "sonnet"]
        )
        XCTAssertEqual(
            AgentLauncher.buildManagedLaunchArguments(
                providerId: "codex",
                model: "gpt-5.4",
                cliSessionId: nil,
                resumeSessionId: "codex-2222"
            ),
            ["-m", "gpt-5.4", "resume", "codex-2222"]
        )
        XCTAssertEqual(
            AgentLauncher.buildManagedLaunchArguments(
                providerId: "agy",
                model: "pro",
                cliSessionId: nil,
                resumeSessionId: "agy-3333"
            ),
            ["--resume", "agy-3333", "--model", "pro"]
        )

        // 3. Control API `POST /agents/{pid}/send` still refuses raw `/resume` injection into worker PTYs.
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                activeManagedSessions: {
                    [ManagedSessionSummary(pid: 78001, sessionId: "ap-pty-78001", providerId: "claude", directoryPath: "/tmp")]
                },
                isManagedPTY: { $0 == 78001 },
                sendText: { _, _ in nil }
            )
        )
        let sendRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/78001/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "/resume"] as [String: Any])
            )
        )
        XCTAssertEqual(sendRes.statusCode, 400)
        let errJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: sendRes.body) as? [String: Any])
        XCTAssertEqual(errJSON["error"] as? String, "interactive_tui_command_blocked")
    }

    func testSessionHistoryCatalogListsClaudeCodexAndAgySessions() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("agentpet-resume-catalog-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let cwd = "/Users/demo/Workspace/AgentPet-Orchestrator"
        let now = Date()

        // --- Claude fixture ---
        let claudeRoot = tempRoot.appendingPathComponent("claude-projects", isDirectory: true)
        let projectDir = claudeRoot.appendingPathComponent(ClaudeAgentProvider.encodeProjectPath(cwd), isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let olderId = "11111111-1111-4111-8111-111111111111"
        let newerId = "22222222-2222-4222-8222-222222222222"
        let emptyId = "33333333-3333-4333-8333-333333333333"

        let olderURL = projectDir.appendingPathComponent("\(olderId).jsonl")
        let olderContent = """
        {"type":"user","isMeta":true,"sessionId":"\(olderId)","message":{"role":"user","content":"<local-command-caveat>ignored</local-command-caveat>"}}
        {"type":"user","sessionId":"\(olderId)","message":{"role":"user","content":"幫我修正 force 停止後的僵屍行程問題"}}
        {"type":"assistant","sessionId":"\(olderId)","message":{"role":"assistant","content":[{"type":"text","text":"已完成子行程回收修復。"}]}}
        """ + "\n"
        try olderContent.write(to: olderURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: olderURL.path)

        let newerURL = projectDir.appendingPathComponent("\(newerId).jsonl")
        let newerContent = """
        {"type":"user","sessionId":"\(newerId)","message":{"role":"user","content":"實作原生 resume 清單"}}
        {"type":"custom-title","sessionId":"\(newerId)","customTitle":"原生 Resume 功能開發"}
        {"type":"assistant","sessionId":"\(newerId)","message":{"role":"assistant","content":[{"type":"text","text":"已開始實作 SessionHistoryCatalog。"}]}}
        """ + "\n"
        try newerContent.write(to: newerURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: newerURL.path)

        // Meta-only file should be ignored.
        let emptyURL = projectDir.appendingPathComponent("\(emptyId).jsonl")
        try (#"{"type":"file-history-snapshot","snapshot":{}}"# + "\n").write(to: emptyURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: emptyURL.path)

        // Subagent sidecar file should be ignored.
        let subagentURL = projectDir.appendingPathComponent("agent-sub999.jsonl")
        try (#"{"type":"user","message":{"role":"user","content":"subagent prompt"}}"# + "\n").write(to: subagentURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: subagentURL.path)

        // --- Codex fixture ---
        let codexRoot = tempRoot.appendingPathComponent("codex-sessions", isDirectory: true)
        let codexDayDir = codexRoot.appendingPathComponent("2026/12/29", isDirectory: true)
        try fm.createDirectory(at: codexDayDir, withIntermediateDirectories: true)

        let codexMatchId = "44444444-4444-4444-8444-444444444444"
        let codexOtherId = "55555555-5555-4555-8555-555555555555"

        let codexMatchURL = codexDayDir.appendingPathComponent("rollout-2026-12-29-\(codexMatchId).jsonl")
        let codexMatchContent = """
        {"type":"session_meta","payload":{"id":"\(codexMatchId)","cwd":"\(cwd)"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"<environment_context>skip me</environment_context>"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"檢查 Codex resume 參數是否正確"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"參數正確。"}}
        """ + "\n"
        try codexMatchContent.write(to: codexMatchURL, atomically: true, encoding: .utf8)

        let codexOtherURL = codexDayDir.appendingPathComponent("rollout-2026-12-29-\(codexOtherId).jsonl")
        let codexOtherContent = """
        {"type":"session_meta","payload":{"id":"\(codexOtherId)","cwd":"/Users/demo/Workspace/OtherRepo"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"另一個專案的對話"}}
        """ + "\n"
        try codexOtherContent.write(to: codexOtherURL, atomically: true, encoding: .utf8)

        // --- Agy fixture ---
        let agyRoot = tempRoot.appendingPathComponent("agy-brain", isDirectory: true)
        let agyConvId = "agy-conv-abc12345"
        let agyConvDir = agyRoot.appendingPathComponent(agyConvId, isDirectory: true)
        try fm.createDirectory(at: agyConvDir, withIntermediateDirectories: true)

        let agyTranscriptURL = agyConvDir.appendingPathComponent("transcript.jsonl")
        let agyContent = """
        {"conversation_id":"\(agyConvId)","role":"user","content":"整理 \(cwd) 的架構說明"}
        {"conversation_id":"\(agyConvId)","role":"assistant","content":"已整理完成。"}
        """ + "\n"
        try agyContent.write(to: agyTranscriptURL, atomically: true, encoding: .utf8)

        let roots = SessionHistoryCatalog.Roots(
            claudeProjectsRoot: claudeRoot,
            codexSessionsRoot: codexRoot,
            agyBrainRoot: agyRoot
        )

        // Verify Claude discovery, ordering, custom title preference, filtering, and active flags.
        let claudeSessions = SessionHistoryCatalog.listSessions(
            providerId: "claude",
            cwd: cwd,
            limit: 10,
            currentSessionId: newerId,
            activeSessionIds: [olderId],
            roots: roots
        )
        XCTAssertEqual(claudeSessions.map(\.id), [newerId, olderId])
        XCTAssertEqual(claudeSessions[0].title, "原生 Resume 功能開發")
        XCTAssertTrue(claudeSessions[0].isCurrentSession)
        XCTAssertFalse(claudeSessions[0].isActiveInOtherAgent)
        XCTAssertEqual(claudeSessions[1].title, "幫我修正 force 停止後的僵屍行程問題")
        XCTAssertFalse(claudeSessions[1].isCurrentSession)
        XCTAssertTrue(claudeSessions[1].isActiveInOtherAgent)

        // Verify Codex discovery filters by cwd and skips noisy system preamble.
        let codexSessions = SessionHistoryCatalog.listSessions(
            providerId: "codex",
            cwd: cwd,
            limit: 10,
            roots: roots
        )
        XCTAssertEqual(codexSessions.map(\.id), [codexMatchId])
        XCTAssertEqual(codexSessions.first?.title, "檢查 Codex resume 參數是否正確")

        // Verify Agy discovery and explicit `--resume` log lookup.
        let agySessions = SessionHistoryCatalog.listSessions(
            providerId: "agy",
            cwd: cwd,
            limit: 10,
            roots: roots
        )
        XCTAssertEqual(agySessions.map(\.id), [agyConvId])
        let agyProvider = AgyAgentProvider(brainRootURL: agyRoot)
        let exactAgyLog = agyProvider.locateLatestTranscript(for: cwd, launchArgs: "agy --resume \(agyConvId)")
        XCTAssertEqual(exactAgyLog?.standardizedFileURL, agyTranscriptURL.standardizedFileURL)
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

    func testStructuredTransportParsersAndSubcommandExclusions() throws {
        // 1. Claude stream-json NDJSON parsing (fault-tolerant on unknown events).
        let initParsed = ClaudeStreamJSONTransport.parseNDJSONLine(
            #"{"type":"system","subtype":"init","session_id":"sid-claude-1","transcript_path":"/tmp/s1.jsonl"}"#
        )
        XCTAssertEqual(initParsed.events, [.sessionReady(sessionId: "sid-claude-1", transcriptPath: "/tmp/s1.jsonl")])

        let deltaParsed = ClaudeStreamJSONTransport.parseNDJSONLine(
            #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello "}}}"#
        )
        XCTAssertEqual(deltaParsed.events, [.assistantDelta("Hello ")])

        let toolParsed = ClaudeStreamJSONTransport.parseNDJSONLine(
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"swift test"}},{"type":"text","text":"Running tests"}]}}"#
        )
        XCTAssertEqual(toolParsed.events, [
            .toolActivity(name: "Bash", summary: "Bash: swift test"),
            .assistantMessage("Running tests")
        ])

        let controlParsed = ClaudeStreamJSONTransport.parseNDJSONLine(
            #"{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build"}}}"#
        )
        XCTAssertEqual(controlParsed.events.count, 2)
        if case .approvalRequired(let req) = controlParsed.events[1] {
            XCTAssertEqual(req.id, "req-1")
            XCTAssertEqual(req.toolName, "Bash")
            XCTAssertTrue(req.detail.contains("rm -rf build"))
        } else {
            XCTFail("Expected approvalRequired event")
        }

        let unknownParsed = ClaudeStreamJSONTransport.parseNDJSONLine(#"{"type":"future_event_v9","foo":"bar"}"#)
        XCTAssertTrue(unknownParsed.events.isEmpty)

        // 2. Codex App Server notification & approval parsers.
        let codexDelta = CodexAppServerTransport.parseNotification(method: "item/agentMessage/delta", params: ["delta": "Hi"])
        XCTAssertEqual(codexDelta, [.assistantDelta("Hi")])
        let codexDone = CodexAppServerTransport.parseNotification(method: "turn/completed", params: ["result": "All done"])
        XCTAssertEqual(codexDone, [.turnCompleted(result: "All done"), .stateChanged(.idle)])
        let codexApproval = CodexAppServerTransport.parseApprovalRequest(
            rpcId: JSONValueBox(99),
            method: "item/commandExecution/requestApproval",
            params: ["itemId": "cmd-99", "command": "git status"]
        )
        XCTAssertEqual(codexApproval.id, "cmd-99")
        XCTAssertEqual(codexApproval.detail, "git status")

        // 3. Agy ACP notification & permission parsers.
        let acpDelta = AgyACPTransport.parseSessionUpdate([
            "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "ACP OK"] as [String: Any]] as [String: Any]
        ])
        XCTAssertEqual(acpDelta, [.assistantDelta("ACP OK")])
        let acpPerm = AgyACPTransport.parsePermissionRequest(params: [
            "toolCall": ["toolCallId": "tc-1", "title": "Execute Shell", "kind": "execute", "rawInput": ["command": "ls -la"] as [String: Any]] as [String: Any],
            "options": [
                ["optionId": "opt-allow", "kind": "allow_once", "name": "Allow once"] as [String: Any],
                ["optionId": "opt-deny", "kind": "reject_once", "name": "Reject once"] as [String: Any]
            ]
        ])
        XCTAssertEqual(acpPerm.request.id, "tc-1")
        XCTAssertEqual(acpPerm.allowOptionId, "opt-allow")
        XCTAssertEqual(acpPerm.rejectOptionId, "opt-deny")

        // 4. External process matchers exclude structured transport subprocesses (`codex app-server`, `agy acp`).
        let codexProvider = CodexAgentProvider()
        XCTAssertFalse(codexProvider.matches(process: ProcessEntry(pid: 500, comm: "codex", args: "codex app-server")))
        XCTAssertTrue(codexProvider.matches(process: ProcessEntry(pid: 501, comm: "codex", args: "codex")))
        let agyProvider = AgyAgentProvider()
        XCTAssertFalse(agyProvider.matches(process: ProcessEntry(pid: 502, comm: "agy", args: "agy acp")))
        XCTAssertTrue(agyProvider.matches(process: ProcessEntry(pid: 503, comm: "agy", args: "agy")))
    }

    func testClaudeStreamJSONControlPlaneEndToEndWithMockSubprocess() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-mock-claude-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let builtArgs = ClaudeStreamJSONTransport.buildArguments(model: "sonnet", sessionId: "sid-1", resumeSessionId: nil)
        let permFlagIdx = try XCTUnwrap(builtArgs.firstIndex(of: "--permission-prompt-tool"))
        XCTAssertEqual(builtArgs[builtArgs.index(after: permFlagIdx)], "stdio")

        let capturedResponseURL = tempDir.appendingPathComponent("control_response.json")
        let mockScriptURL = tempDir.appendingPathComponent("mock-claude.sh")
        let mockScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"mock-claude-sid-001"}\\n'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"user"'*)
              printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Working... "}}}\\n'
              printf '{"type":"control_request","request_id":"perm-42","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"echo hi"}}}\\n'
              ;;
            *'"type":"control_response"'*)
              printf '%s\\n' "$line" > "\(capturedResponseURL.path)"
              printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"echo hi"}},{"type":"text","text":"APPROVED-AND-DONE"}]}}\\n'
              printf '{"type":"result","subtype":"success","result":"APPROVED-AND-DONE","session_id":"mock-claude-sid-001"}\\n'
              ;;
          esac
        done
        """
        try mockScript.write(to: mockScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScriptURL.path)

        let registry = StructuredWorkerRegistry { _, _ in
            ClaudeStreamJSONTransport(executableURL: mockScriptURL)
        }
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: registry
            ),
            configuration: .init(
                waitPollIntervalSeconds: 0.05,
                minWaitTimeoutSeconds: 0.5,
                workerBackend: .structured
            )
        )

        let managerPid: Int32 = 90001
        let spawnRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/spawn",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: try JSONSerialization.data(withJSONObject: [
                    "providerId": "claude",
                    "directoryPath": tempDir.path,
                    "initialPrompt": "Run echo hi"
                ] as [String: Any])
            )
        )
        XCTAssertEqual(spawnRes.statusCode, 200)
        let spawnJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: spawnRes.body) as? [String: Any])
        XCTAssertEqual(spawnJSON["transportMode"] as? String, "structured")
        let workerPid = Int32(try XCTUnwrap(spawnJSON["pid"] as? Int))

        // Wait should return immediately with waiting_approval once control_request arrives.
        let wait1 = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/wait",
                body: try JSONSerialization.data(withJSONObject: ["pids": [Int(workerPid)], "timeoutSeconds": 3.0] as [String: Any])
            )
        )
        XCTAssertEqual(wait1.statusCode, 200)
        let wait1JSON = try XCTUnwrap(JSONSerialization.jsonObject(with: wait1.body) as? [String: Any])
        let wait1Results = try XCTUnwrap(wait1JSON["results"] as? [[String: Any]])
        XCTAssertEqual(wait1Results.first?["state"] as? String, "waiting_approval")
        XCTAssertEqual(wait1Results.first?["reason"] as? String, "waiting_approval")

        // Sending a new prompt while waiting for human approval must be blocked with 409.
        let blockedSend = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/\(workerPid)/send",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: try JSONSerialization.data(withJSONObject: ["text": "bypass"] as [String: Any])
            )
        )
        XCTAssertEqual(blockedSend.statusCode, 409)

        // Human clicks Allow in AgentPet desktop UI -> worker completes turn cleanly.
        try await registry.respondApproval(pid: workerPid, requestId: "perm-42", allow: true)

        let wait2 = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/wait",
                body: try JSONSerialization.data(withJSONObject: ["pids": [Int(workerPid)], "timeoutSeconds": 3.0] as [String: Any])
            )
        )
        XCTAssertEqual(wait2.statusCode, 200)
        let wait2JSON = try XCTUnwrap(JSONSerialization.jsonObject(with: wait2.body) as? [String: Any])
        let wait2Results = try XCTUnwrap(wait2JSON["results"] as? [[String: Any]])
        XCTAssertEqual(wait2Results.first?["reason"] as? String, "completed")
        XCTAssertEqual(wait2Results.first?["lastAssistantMessage"] as? String, "APPROVED-AND-DONE")

        // Verify the exact control_response wire payload carries original input in `updatedInput`.
        let rawControlResp = try Data(contentsOf: capturedResponseURL)
        let controlRespJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: rawControlResp) as? [String: Any])
        XCTAssertEqual(controlRespJSON["type"] as? String, "control_response")
        let outerResp = try XCTUnwrap(controlRespJSON["response"] as? [String: Any])
        XCTAssertEqual(outerResp["subtype"] as? String, "success")
        XCTAssertEqual(outerResp["request_id"] as? String, "perm-42")
        let innerResp = try XCTUnwrap(outerResp["response"] as? [String: Any])
        XCTAssertEqual(innerResp["behavior"] as? String, "allow")
        let updatedInput = try XCTUnwrap(innerResp["updatedInput"] as? [String: Any])
        XCTAssertEqual(updatedInput["command"] as? String, "echo hi")

        // GET /agents/{pid}/output returns in-memory messages without reading any `.jsonl` on disk.
        let outRes = control.handle(request: .init(method: "GET", path: "/agents/\(workerPid)/output", body: Data()))
        XCTAssertEqual(outRes.statusCode, 200)
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: outRes.body) as? [String: Any])
        XCTAssertEqual(outJSON["sessionId"] as? String, "mock-claude-sid-001")
        XCTAssertEqual(outJSON["transportMode"] as? String, "structured")
        let outMessages = try XCTUnwrap(outJSON["messages"] as? [[String: Any]])
        XCTAssertTrue(outMessages.contains { ($0["role"] as? String) == "assistant" && ($0["text"] as? String) == "APPROVED-AND-DONE" })

        // Cross-manager delete is still rejected with 403.
        let forbiddenDel = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(workerPid)",
                headers: ["x-agentpet-caller-pid": "99999"],
                body: Data()
            )
        )
        XCTAssertEqual(forbiddenDel.statusCode, 403)

        // Owning manager stops the worker cleanly with zero zombie process left behind.
        let okDel = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(workerPid)",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: Data()
            )
        )
        XCTAssertEqual(okDel.statusCode, 200)
        XCTAssertFalse(registry.isStructuredWorker(pid: workerPid))
        XCTAssertFalse(ProcessTreeTerminator.isProcessAlive(workerPid))
    }

    func testCodexAndAgyJSONRPCTransportsEndToEndWithMockSubprocesses() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-mock-rpc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Mock `codex app-server` script
        let mockCodexURL = tempDir.appendingPathComponent("mock-codex.sh")
        let mockCodexScript = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"mock-codex"}}}\\n'
              ;;
            *'"method":"thread/start"'*)
              printf '{"jsonrpc":"2.0","id":2,"result":{"thread":{"id":"thr-codex-001"}}}\\n'
              ;;
            *'"method":"turn/start"'*)
              printf '{"jsonrpc":"2.0","id":3,"result":{"turn":{"id":"turn-1"}}}\\n'
              printf '{"jsonrpc":"2.0","method":"item/commandExecution/requestApproval","id":101,"params":{"itemId":"cmd-1","command":"swift build"}}\\n'
              ;;
            *'"decision":"accept"'*)
              printf '{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"delta":"CODEX-"}}\\n'
              printf '{"jsonrpc":"2.0","method":"item/completed","params":{"item":{"type":"agentMessage","text":"CODEX-OK"}}}\\n'
              printf '{"jsonrpc":"2.0","method":"turn/completed","params":{"result":"CODEX-OK"}}\\n'
              ;;
          esac
        done
        """
        try mockCodexScript.write(to: mockCodexURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodexURL.path)

        let codexRegistry = StructuredWorkerRegistry { _, _ in
            CodexAppServerTransport(executableURL: mockCodexURL, arguments: [])
        }
        let codexSnap = try await codexRegistry.spawn(
            providerId: "codex",
            directoryPath: tempDir.path,
            model: "gpt-5.4",
            initialPrompt: "Build project",
            ownerPid: 80001
        )
        XCTAssertEqual(codexSnap.cliSessionId, "thr-codex-001")

        // Poll briefly until approval request is recorded.
        for _ in 0..<40 where codexRegistry.snapshot(for: codexSnap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(codexRegistry.snapshot(for: codexSnap.pid)?.pendingApproval?.id, "cmd-1")

        try await codexRegistry.respondApproval(pid: codexSnap.pid, requestId: "cmd-1", allow: true)
        for _ in 0..<40 where codexRegistry.snapshot(for: codexSnap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let codexFinal = codexRegistry.snapshot(for: codexSnap.pid)
        XCTAssertEqual(codexFinal?.state, .idle)
        XCTAssertEqual(codexFinal?.messages.last(where: { $0.role == .assistant })?.text, "CODEX-OK")
        _ = await codexRegistry.stop(pid: codexSnap.pid, force: false)
        XCTAssertFalse(ProcessTreeTerminator.isProcessAlive(codexSnap.pid))

        // 2. Mock `agy acp` script
        let mockAgyURL = tempDir.appendingPathComponent("mock-agy.sh")
        let mockAgyScript = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}\\n'
              ;;
            *'"method":"session/new"'*)
              printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-sess-001"}}\\n'
              ;;
            *'"method":"session/prompt"'*)
              printf '{"jsonrpc":"2.0","method":"session/request_permission","id":201,"params":{"toolCall":{"toolCallId":"tc-9","title":"Run Tests","kind":"execute"},"options":[{"optionId":"allow-once","kind":"allow_once","name":"Allow"},{"optionId":"reject-once","kind":"reject_once","name":"Deny"}]}}\\n'
              ;;
            *'"allow-once"'*)
              printf '{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"AGY-ACP-OK"}}}}\\n'
              printf '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}\\n'
              ;;
          esac
        done
        """
        try mockAgyScript.write(to: mockAgyURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockAgyURL.path)

        let agyRegistry = StructuredWorkerRegistry { _, _ in
            AgyACPTransport(executableURL: mockAgyURL, arguments: [])
        }
        let agySnap = try await agyRegistry.spawn(
            providerId: "agy",
            directoryPath: tempDir.path,
            initialPrompt: "Run tests",
            ownerPid: 80001
        )
        XCTAssertEqual(agySnap.cliSessionId, "acp-sess-001")

        for _ in 0..<40 where agyRegistry.snapshot(for: agySnap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(agyRegistry.snapshot(for: agySnap.pid)?.pendingApproval?.id, "tc-9")

        try await agyRegistry.respondApproval(pid: agySnap.pid, requestId: "tc-9", allow: true)
        for _ in 0..<40 where agyRegistry.snapshot(for: agySnap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let agyFinal = agyRegistry.snapshot(for: agySnap.pid)
        XCTAssertEqual(agyFinal?.state, .idle)
        XCTAssertEqual(agyFinal?.messages.last(where: { $0.role == .assistant })?.text, "AGY-ACP-OK")
        _ = await agyRegistry.stop(pid: agySnap.pid, force: false)
        XCTAssertFalse(ProcessTreeTerminator.isProcessAlive(agySnap.pid))
    }

    func testClaudeResultPermissionDenialsAndControlRequestFiltering() async throws {
        // 1. Non-permission control_request subtypes must be ignored (no approval card).
        let interruptParsed = ClaudeStreamJSONTransport.parseNDJSONLine(
            #"{"type":"control_request","request_id":"ctrl-1","request":{"subtype":"interrupt"}}"#
        )
        XCTAssertTrue(interruptParsed.events.isEmpty)
        XCTAssertNil(interruptParsed.controlRequestInput)

        let setModelParsed = ClaudeStreamJSONTransport.parseNDJSONLine(
            #"{"type":"control_request","request_id":"ctrl-2","request":{"subtype":"set_model","model":"sonnet"}}"#
        )
        XCTAssertTrue(setModelParsed.events.isEmpty)
        XCTAssertNil(setModelParsed.controlRequestInput)

        // 2. Multi-item `permission_denials` preserves all denied items in the approval detail.
        let multiDenialLine = #"{"type":"result","subtype":"success","result":"Blocked by permissions","session_id":"sid-denial","permission_denials":[{"tool_name":"Bash","tool_use_id":"tu-1","tool_input":{"command":"rm -rf build"}},{"tool_name":"Write","tool_use_id":"tu-2","tool_input":{"file_path":"/tmp/secret.env"}}]}"#
        let parsedDenials = ClaudeStreamJSONTransport.parseNDJSONLine(multiDenialLine)
        let approvalEvent = parsedDenials.events.compactMap { event -> ApprovalRequest? in
            if case .approvalRequired(let req) = event { return req }
            return nil
        }.first
        let denialReq = try XCTUnwrap(approvalEvent)
        XCTAssertEqual(denialReq.id, "tu-1")
        XCTAssertTrue(denialReq.title.contains("2 項"))
        XCTAssertTrue(denialReq.detail.contains("rm -rf build"))
        XCTAssertTrue(denialReq.detail.contains("secret.env"))

        // 3. End-to-end: responding to a `result` permission_denials approval clears waiting state cleanly.
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-claude-denial-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let mockScriptURL = tempDir.appendingPathComponent("mock-claude-denial.sh")
        let mockScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"mock-denial-sid"}\\n'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"user"'*)
              printf '{"type":"result","subtype":"success","result":"Needs permission","session_id":"mock-denial-sid","permission_denials":[{"tool_name":"Bash","tool_use_id":"tu-denial-1","tool_input":{"command":"rm -rf build"}},{"tool_name":"Write","tool_use_id":"tu-denial-2","tool_input":{"file_path":"/tmp/out.txt"}}]}\\n'
              ;;
          esac
        done
        """
        try mockScript.write(to: mockScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScriptURL.path)

        let registry = StructuredWorkerRegistry { _, _ in
            ClaudeStreamJSONTransport(executableURL: mockScriptURL)
        }
        let snap = try await registry.spawn(
            providerId: "claude",
            directoryPath: tempDir.path,
            initialPrompt: "Clean build",
            ownerPid: 91001
        )
        defer {
            Task { _ = await registry.stop(pid: snap.pid, force: true) }
        }

        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let waitingSnap = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(waitingSnap.state, .waiting)
        XCTAssertEqual(waitingSnap.pendingApproval?.id, "tu-denial-1")
        XCTAssertTrue(waitingSnap.pendingApproval?.detail.contains("rm -rf build") == true)
        XCTAssertTrue(waitingSnap.pendingApproval?.detail.contains("out.txt") == true)

        // Calling respondApproval must NOT throw approvalNotPending and must transition back to `.idle`.
        try await registry.respondApproval(pid: snap.pid, requestId: "tu-denial-1", allow: true)
        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let clearedSnap = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(clearedSnap.state, .idle)
        XCTAssertNil(clearedSnap.pendingApproval)

        _ = await registry.stop(pid: snap.pid, force: false)
    }

    func testAgyACPRespondApprovalThrowsAndStaysWaitingWhenAllowOptionMissing() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-acp-no-allow-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let cancelledMarkerURL = tempDir.appendingPathComponent("cancelled.marker")
        let mockAgyURL = tempDir.appendingPathComponent("mock-agy-no-allow.sh")
        let mockAgyScript = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}\\n'
              ;;
            *'"method":"session/new"'*)
              printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-no-allow-001"}}\\n'
              ;;
            *'"method":"session/prompt"'*)
              printf '{"jsonrpc":"2.0","method":"session/request_permission","id":301,"params":{"toolCall":{"toolCallId":"tc-no-allow","title":"Dangerous Op","kind":"execute"},"options":[{"optionId":"reject-only","kind":"reject_once","name":"Reject"}]}}\\n'
              ;;
            *'"cancelled"'*)
              echo "cancelled" > "\(cancelledMarkerURL.path)"
              ;;
            *'"reject-only"'*)
              printf '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}\\n'
              ;;
          esac
        done
        """
        try mockAgyScript.write(to: mockAgyURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockAgyURL.path)

        let registry = StructuredWorkerRegistry { _, _ in
            AgyACPTransport(executableURL: mockAgyURL, arguments: [])
        }
        let snap = try await registry.spawn(
            providerId: "agy",
            directoryPath: tempDir.path,
            initialPrompt: "Run op",
            ownerPid: 91002
        )
        defer {
            Task { _ = await registry.stop(pid: snap.pid, force: true) }
        }

        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(registry.snapshot(for: snap.pid)?.state, .waiting)
        XCTAssertEqual(registry.snapshot(for: snap.pid)?.pendingApproval?.id, "tc-no-allow")

        // Attempting `allow: true` without an allow optionId must fail without sending `cancelled` or flipping to `.working`.
        do {
            try await registry.respondApproval(pid: snap.pid, requestId: "tc-no-allow", allow: true)
            XCTFail("Expected WorkerTransportError.protocolError when allowOptionId is missing")
        } catch WorkerTransportError.protocolError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        let stillWaiting = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(stillWaiting.state, .waiting)
        XCTAssertEqual(stillWaiting.pendingApproval?.id, "tc-no-allow")
        XCTAssertFalse(fm.fileExists(atPath: cancelledMarkerURL.path))

        // Denying (`allow: false`) should still succeed using `reject-only`.
        try await registry.respondApproval(pid: snap.pid, requestId: "tc-no-allow", allow: false)
        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(registry.snapshot(for: snap.pid)?.state, .idle)
        XCTAssertNil(registry.snapshot(for: snap.pid)?.pendingApproval)

        _ = await registry.stop(pid: snap.pid, force: false)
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

    func testUserLaunchedStructuredAgentsQuotaProtectionAndErrorHandling() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-gui-structured-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let mockScriptURL = tempDir.appendingPathComponent("mock-gui-claude.sh")
        let mockScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"gui-sid-001"}\\n'
        while IFS= read -r line; do
          :
        done
        """
        try mockScript.write(to: mockScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScriptURL.path)

        let registry = StructuredWorkerRegistry { _, _ in
            ClaudeStreamJSONTransport(executableURL: mockScriptURL)
        }

        // 1. Invalid directory fails cleanly without leaking any active worker entry.
        do {
            _ = try await registry.spawn(
                providerId: "claude",
                directoryPath: tempDir.appendingPathComponent("does-not-exist").path,
                model: "sonnet",
                initialPrompt: nil,
                ownerPid: nil
            )
            XCTFail("Expected WorkerTransportError.invalidDirectory")
        } catch WorkerTransportError.invalidDirectory {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(registry.activeWorkerCount, 0)

        // 2. GUI manual structured spawns (`ownerPid: nil`) are exempt from the per-manager 6-worker cap.
        var guiPids: [Int32] = []
        defer {
            for pid in guiPids {
                _ = registry.stopSync(pid: pid, force: true)
            }
        }
        for _ in 0..<7 {
            let snap = try await registry.spawn(
                providerId: "claude",
                directoryPath: tempDir.path,
                model: "sonnet",
                initialPrompt: nil,
                ownerPid: nil
            )
            XCTAssertNil(snap.ownerPid)
            XCTAssertEqual(snap.model, "sonnet")
            guiPids.append(snap.pid)
        }
        XCTAssertEqual(registry.activeWorkerCount, 7)

        // 3. Control API manager can still spawn its own worker (user-launched structured agents do not consume manager quota)
        // and cannot delete a user-launched (`ownerPid == nil`) structured agent (403 Forbidden).
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: registry
            ),
            configuration: .init(
                maxWorkersPerManager: 6,
                workerBackend: .structured
            )
        )
        let managerPid: Int32 = 92001
        let managerSpawn = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/spawn",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: try JSONSerialization.data(withJSONObject: [
                    "providerId": "claude",
                    "directoryPath": tempDir.path
                ] as [String: Any])
            )
        )
        XCTAssertEqual(managerSpawn.statusCode, 200)
        let managerSpawnJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: managerSpawn.body) as? [String: Any])
        let workerPid = Int32(try XCTUnwrap(managerSpawnJSON["pid"] as? Int))
        guiPids.append(workerPid)

        let forbiddenDelete = control.handle(
            request: .init(
                method: "DELETE",
                path: "/agents/\(guiPids[0])",
                headers: ["x-agentpet-caller-pid": "\(managerPid)"],
                body: Data()
            )
        )
        XCTAssertEqual(forbiddenDelete.statusCode, 403)

        // 4. Stopping a GUI structured agent cleanly terminates its process tree.
        let targetPid = guiPids.removeFirst()
        let stopped = await registry.stop(pid: targetPid, force: false)
        XCTAssertTrue(stopped)
        XCTAssertFalse(registry.isStructuredWorker(pid: targetPid))
        XCTAssertFalse(ProcessTreeTerminator.isProcessAlive(targetPid))
    }

    func testNumberedAssistantReplyWithShiftTabStatusBarNotMisclassifiedAsPrompt() {
        // Reproduces real Claude Code TUI screen: numbered assistant markdown reply above idle composer
        // and permanent `shift+tab to cycle` status bar (must NOT trigger interactive prompt or block sending).
        let claudeIdleWithNumberedReply = """
        commit 前請確認兩點：
        1. 換行位置是我推測的。你貼的文字把換行變成了空格，我在以下位置放了 \\n，請跟 DB 原文對一下：
           • 選擇頁：「請選擇您要使用的驗證方式」之後、每個欄位之間，以及「請確認手機號碼...」前空一行。
           • OTP 頁：驗證碼發送、網頁識別碼、消費金額各一行。
           • OOB 頁：步驟 1、步驟 2 各一行，空一行後接消費金額。
        2. 客服電話是 0800-000-000。看起來是佔位號碼，我照原樣寫入，每家新銀行都會帶到，要上線前得由各銀行自行改掉。
        ──────────────────────────────────────────────────────────
        ❯ Try "commit 吧"
        ──────────────────────────────────────────────────────────
          ⏵⏵ accept edits on (shift+tab to cycle)
        """
        XCTAssertNil(TerminalInputInjector.parseInteractivePrompt(paneTail: claudeIdleWithNumberedReply))
        let activity1 = TerminalInputInjector.parsePaneActivity(paneTail: claudeIdleWithNumberedReply)
        XCTAssertFalse(activity1.isWaitingApproval)
        XCTAssertEqual(activity1.kind, .idlePrompt)

        // Even with bypass permissions mode bar and bare prompt, numbered prose is never an interactive menu.
        let claudeBypassBar = """
        1. First item to confirm
        2. Second item to confirm
        ──────────────────────────────────────────────────────────
        ❯
        ──────────────────────────────────────────────────────────
          ⏵⏵ bypass permissions on (shift+tab to cycle)
        """
        XCTAssertNil(TerminalInputInjector.parseInteractivePrompt(paneTail: claudeBypassBar))
        XCTAssertFalse(TerminalInputInjector.parsePaneActivity(paneTail: claudeBypassBar).isWaitingApproval)
    }

    func testPermissionModesForClaudeCodexLauncherAndMCPGuard() async throws {
        // 1. Claude stream-json CLI arguments map permission modes accurately.
        let askArgs = ClaudeStreamJSONTransport.buildArguments(model: nil, sessionId: "s1", resumeSessionId: nil, permissionMode: .ask)
        XCTAssertFalse(askArgs.contains("--permission-mode"))

        let editArgs = ClaudeStreamJSONTransport.buildArguments(model: nil, sessionId: "s1", resumeSessionId: nil, permissionMode: .acceptEdits)
        let editIdx = try XCTUnwrap(editArgs.firstIndex(of: "--permission-mode"))
        XCTAssertEqual(editArgs[editArgs.index(after: editIdx)], "acceptEdits")

        let bypassArgs = ClaudeStreamJSONTransport.buildArguments(model: nil, sessionId: "s1", resumeSessionId: nil, permissionMode: .bypassAll)
        let bypassIdx = try XCTUnwrap(bypassArgs.firstIndex(of: "--permission-mode"))
        XCTAssertEqual(bypassArgs[bypassArgs.index(after: bypassIdx)], "bypassPermissions")

        // 2. AgentLaunchRequest enforces `.ask` for MCP workers (`ownerPid != nil`) while preserving mode for GUI (`ownerPid == nil`).
        let guiReq = AgentLaunchRequest(providerId: "claude", directoryPath: "/tmp", mode: .backgroundBuiltIn, ownerPid: nil, permissionMode: .bypassAll)
        XCTAssertEqual(guiReq.permissionMode, .bypassAll)
        let mcpReq = AgentLaunchRequest(providerId: "claude", directoryPath: "/tmp", mode: .backgroundBuiltIn, ownerPid: 12345, permissionMode: .bypassAll)
        XCTAssertEqual(mcpReq.permissionMode, .ask)

        XCTAssertEqual(AgentLauncher.permissionModeArguments(for: "claude", mode: .acceptEdits), ["--permission-mode", "acceptEdits"])
        XCTAssertEqual(AgentLauncher.permissionModeArguments(for: "codex", mode: .bypassAll), ["--dangerously-bypass-approvals-and-sandbox"])

        // 3. End-to-end: switching a GUI structured Claude agent live from `.ask` to `.bypassAll`
        // auto-approves a pending Bash control_request AND auto-approves subsequent tool requests,
        // while MCP-owned workers (`ownerPid != nil`) refuse permission mode elevation.
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-perm-mode-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let mockScriptURL = tempDir.appendingPathComponent("mock-claude-perm.sh")
        let mockScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"perm-mode-sid"}\\n'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"user"'*)
              printf '{"type":"control_request","request_id":"perm-live-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"git status"}}}\\n'
              ;;
            *'"type":"control_response"'*)
              printf '{"type":"result","subtype":"success","result":"AUTO-APPROVED-OK","session_id":"perm-mode-sid"}\\n'
              ;;
          esac
        done
        """
        try mockScript.write(to: mockScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScriptURL.path)

        let registry = StructuredWorkerRegistry { _, _ in
            ClaudeStreamJSONTransport(executableURL: mockScriptURL)
        }

        // GUI-launched (`ownerPid: nil`) starts in `.ask`, hits waiting approval, then switches live to `.bypassAll`.
        let guiSnap = try await registry.spawn(
            providerId: "claude",
            directoryPath: tempDir.path,
            initialPrompt: "Check git status",
            ownerPid: nil,
            permissionMode: .ask
        )
        defer {
            _ = registry.stopSync(pid: guiSnap.pid, force: true)
        }
        XCTAssertEqual(guiSnap.permissionMode, .ask)

        for _ in 0..<40 where registry.snapshot(for: guiSnap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(registry.snapshot(for: guiSnap.pid)?.pendingApproval?.id, "perm-live-1")

        try await registry.setPermissionMode(pid: guiSnap.pid, mode: .bypassAll)
        for _ in 0..<40 where registry.snapshot(for: guiSnap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let afterSwitch = try XCTUnwrap(registry.snapshot(for: guiSnap.pid))
        XCTAssertEqual(afterSwitch.permissionMode, .bypassAll)
        XCTAssertNil(afterSwitch.pendingApproval)
        XCTAssertEqual(afterSwitch.messages.last(where: { $0.role == .assistant })?.text, "AUTO-APPROVED-OK")

        // MCP-launched (`ownerPid: 77777`) MUST remain `.ask` even if `.bypassAll` was passed, and reject live elevation.
        let mcpSnap = try await registry.spawn(
            providerId: "claude",
            directoryPath: tempDir.path,
            initialPrompt: nil,
            ownerPid: 77777,
            permissionMode: .bypassAll
        )
        defer {
            _ = registry.stopSync(pid: mcpSnap.pid, force: true)
        }
        XCTAssertEqual(mcpSnap.permissionMode, .ask)
        do {
            try await registry.setPermissionMode(pid: mcpSnap.pid, mode: .bypassAll)
            XCTFail("Expected MCP worker to reject permission mode elevation")
        } catch WorkerTransportError.unsupportedOperation {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testParallelApprovalQueueAndSequentialReply() async throws {
        // 1. Claude `result` permission_denials marks ApprovalRequest as non-interactive (`isInteractive == false`).
        let denialLine = #"{"type":"result","subtype":"success","result":"Blocked","session_id":"sid-d","permission_denials":[{"tool_name":"Bash","tool_use_id":"tu-d1","tool_input":{"command":"rm -rf tmp"}}]}"#
        let parsedDenial = ClaudeStreamJSONTransport.parseNDJSONLine(denialLine)
        let denialReq = parsedDenial.events.compactMap { ev -> ApprovalRequest? in
            if case .approvalRequired(let r) = ev { return r }
            return nil
        }.first
        XCTAssertEqual(denialReq?.isInteractive, false)

        // 2. End-to-end parallel tool approval FIFO queue: two `control_request`s arrive in one turn.
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-par-appr-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let mockScriptURL = tempDir.appendingPathComponent("mock-claude-parallel-approvals.sh")
        let mockScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"par-sid"}\\n'
        count=0
        while IFS= read -r line; do
          case "$line" in
            *'"type":"user"'*)
              printf '{"type":"control_request","request_id":"par-req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"echo 1"}}}\\n'
              printf '{"type":"control_request","request_id":"par-req-2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"echo 2"}}}\\n'
              ;;
            *'"type":"control_response"'*)
              count=$((count + 1))
              if [ "$count" -eq 2 ]; then
                sleep 0.25
                printf '{"type":"result","subtype":"success","result":"PAR-BOTH-HANDLED","session_id":"par-sid"}\\n'
              fi
              ;;
          esac
        done
        """
        try mockScript.write(to: mockScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScriptURL.path)

        let registry = StructuredWorkerRegistry { _, _ in
            ClaudeStreamJSONTransport(executableURL: mockScriptURL)
        }
        let snap = try await registry.spawn(
            providerId: "claude",
            directoryPath: tempDir.path,
            initialPrompt: "Run two bash commands"
        )
        defer { _ = registry.stopSync(pid: snap.pid, force: true) }

        for _ in 0..<40 where (registry.snapshot(for: snap.pid)?.pendingApprovalCount ?? 0) < 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let queued = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(queued.pendingApprovalCount, 2)
        XCTAssertEqual(queued.pendingApproval?.id, "par-req-1")
        XCTAssertEqual(queued.pendingApproval?.isInteractive, true)
        XCTAssertEqual(queued.state, .waiting)

        // Reply to first approval: queue must advance to second and remain `.waiting`.
        try await registry.respondApproval(pid: snap.pid, requestId: "par-req-1", allow: true)
        let afterFirst = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(afterFirst.pendingApprovalCount, 1)
        XCTAssertEqual(afterFirst.pendingApproval?.id, "par-req-2")
        XCTAssertEqual(afterFirst.state, .waiting)

        // Deny second approval: queue empties, state must stay `.working` (not prematurely `.idle`)
        // until the CLI emits the turn's `result`.
        try await registry.respondApproval(pid: snap.pid, requestId: "par-req-2", allow: false)
        let immediatelyAfterDeny = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(immediatelyAfterDeny.pendingApprovalCount, 0)
        XCTAssertNil(immediatelyAfterDeny.pendingApproval)
        XCTAssertEqual(immediatelyAfterDeny.state, .working)

        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let finished = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertEqual(finished.state, .idle)
        XCTAssertEqual(finished.messages.last(where: { $0.role == .assistant })?.text, "PAR-BOTH-HANDLED")
    }

    func testTerminationHandlerDrainsTailStdoutWithoutLoss() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-pipe-drain-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. ClaudeStreamJSONTransport: emit a burst ending in `result` and exit immediately (no sleep).
        let claudeBurstURL = tempDir.appendingPathComponent("mock-claude-burst-exit.sh")
        let claudeBurstScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"drain-sid"}\\n'
        i=1
        while [ "$i" -le 20 ]; do
          printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"chunk-%d "}}}\\n' "$i"
          i=$((i + 1))
        done
        printf '{"type":"result","subtype":"success","result":"FINAL-TAIL-RESULT","session_id":"drain-sid"}\\n'
        exit 0
        """
        try claudeBurstScript.write(to: claudeBurstURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeBurstURL.path)

        let transport = ClaudeStreamJSONTransport(executableURL: claudeBurstURL)
        try await transport.start(cwd: tempDir.path, model: nil, initialPrompt: nil)

        var collectedEvents: [WorkerEvent] = []
        for await event in transport.events {
            collectedEvents.append(event)
        }
        let turnIdx = collectedEvents.firstIndex(of: .turnCompleted(result: "FINAL-TAIL-RESULT"))
        let exitIdx = collectedEvents.firstIndex(of: .exited(exitCode: 0))
        XCTAssertNotNil(turnIdx, "Final result line before immediate exit must not be dropped")
        XCTAssertNotNil(exitIdx)
        if let turnIdx, let exitIdx {
            XCTAssertLessThan(turnIdx, exitIdx)
        }

        // 2. StdioJSONRPCClient: emit a burst of JSON-RPC notifications and exit immediately (no sleep).
        let rpcBurstURL = tempDir.appendingPathComponent("mock-rpc-burst-exit.sh")
        let rpcBurstScript = """
        #!/bin/sh
        i=1
        while [ "$i" -le 20 ]; do
          printf '{"jsonrpc":"2.0","method":"item/delta","params":{"seq":%d}}\\n' "$i"
          i=$((i + 1))
        done
        printf '{"jsonrpc":"2.0","method":"turn/completed","params":{"tail":"TAIL-RPC-OK"}}\\n'
        exit 0
        """
        try rpcBurstScript.write(to: rpcBurstURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rpcBurstURL.path)

        final class RpcDrainRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var sawTailCompleted = false
            var exited = false
            var sawTailBeforeExit = false
            func recordNotification(method: String, tail: String?) {
                lock.withLock {
                    if method == "turn/completed", tail == "TAIL-RPC-OK" {
                        sawTailCompleted = true
                    }
                }
            }
            func recordExit() {
                lock.withLock {
                    sawTailBeforeExit = sawTailCompleted
                    exited = true
                }
            }
            func state() -> (exited: Bool, sawTailBeforeExit: Bool) {
                lock.withLock { (exited, sawTailBeforeExit) }
            }
        }

        let recorder = RpcDrainRecorder()
        let rpcClient = StdioJSONRPCClient()
        rpcClient.onNotification = { method, params in
            recorder.recordNotification(method: method, tail: params.dictionary?["tail"] as? String)
        }
        rpcClient.onExit = { _ in
            recorder.recordExit()
        }
        try rpcClient.start(executableURL: rpcBurstURL, arguments: [], cwd: tempDir.path)

        for _ in 0..<60 where !recorder.state().exited {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let finalState = recorder.state()
        XCTAssertTrue(finalState.exited)
        XCTAssertTrue(finalState.sawTailBeforeExit, "Tail JSON-RPC notification must be drained before onExit")
    }

    func testStdioJSONRPCClientSendRequestCancellationCleansUpPending() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-rpc-cancel-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let silentScriptURL = tempDir.appendingPathComponent("mock-rpc-silent.sh")
        let silentScript = """
        #!/bin/sh
        while IFS= read -r _; do :; done
        """
        try silentScript.write(to: silentScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: silentScriptURL.path)

        let client = StdioJSONRPCClient()
        try client.start(executableURL: silentScriptURL, arguments: [], cwd: tempDir.path)
        defer {
            Task { await client.stop(force: true) }
        }

        let pendingTask = Task<JSONValueBox, Error> {
            try await client.sendRequest(method: "session/prompt", params: ["text": "hang"] as [String: Any], timeout: 0)
        }

        for _ in 0..<40 where client.pendingRequestCount == 0 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(client.pendingRequestCount, 1)

        pendingTask.cancel()
        do {
            _ = try await pendingTask.value
            XCTFail("Expected CancellationError when cancelling sendRequest task")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(client.pendingRequestCount, 0, "Cancelled RPC continuation must be removed from pendingRequests")
        await client.stop(force: true)
    }

    func testStructuredWorkerRegistrySendFailureRollsBackMessageAndState() async throws {
        final class FailingSendTransport: AgentWorkerTransport, @unchecked Sendable {
            let providerId: String = "claude"
            let pid: Int32? = 89123
            let sessionId: String? = "rollback-sid"
            let events: AsyncStream<WorkerEvent>
            private let continuation: AsyncStream<WorkerEvent>.Continuation

            init() {
                var cont: AsyncStream<WorkerEvent>.Continuation!
                self.events = AsyncStream<WorkerEvent> { cont = $0 }
                self.continuation = cont
            }

            func start(cwd: String, model: String?, initialPrompt: String?) async throws {
                continuation.yield(.stateChanged(.idle))
            }

            func send(prompt: String) async throws {
                throw WorkerTransportError.protocolError("simulated broken stdin pipe")
            }

            func respondApproval(requestId: String, allow: Bool) async throws {}

            func stop(force: Bool) async throws {
                continuation.yield(.exited(exitCode: 0))
                continuation.finish()
            }
        }

        let registry = StructuredWorkerRegistry { _, _ in FailingSendTransport() }
        let snap = try await registry.spawn(
            providerId: "claude",
            directoryPath: "/tmp",
            initialPrompt: nil
        )
        defer { _ = registry.stopSync(pid: snap.pid, force: true) }

        for _ in 0..<20 where registry.snapshot(for: snap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        do {
            try await registry.send(pid: snap.pid, prompt: "This prompt will fail to write")
            XCTFail("Expected send to throw protocolError")
        } catch WorkerTransportError.protocolError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let afterFail = try XCTUnwrap(registry.snapshot(for: snap.pid))
        XCTAssertTrue(afterFail.messages.isEmpty, "Failed prompt must be rolled back from messages")
        XCTAssertEqual(afterFail.state, .idle, "Failed send must restore previous state instead of staying .working")
    }

    func testAgyACPAcceptEditsWhitelistBlocksDestructiveToolsAndCodexLauncherFlags() {
        // Destructive file tools must NEVER be auto-approved in `.acceptEdits`.
        XCTAssertFalse(AgyACPTransport.shouldAutoApprove(toolKind: "edit", toolTitle: "delete_file", mode: .acceptEdits))
        XCTAssertFalse(AgyACPTransport.shouldAutoApprove(toolKind: "delete_file", toolTitle: nil, mode: .acceptEdits))
        XCTAssertFalse(AgyACPTransport.shouldAutoApprove(toolKind: "file", toolTitle: "remove_file", mode: .acceptEdits))
        XCTAssertFalse(AgyACPTransport.shouldAutoApprove(toolKind: "file", toolTitle: "delete_directory", mode: .acceptEdits))
        XCTAssertFalse(AgyACPTransport.shouldAutoApprove(toolKind: "execute", toolTitle: "Bash", mode: .acceptEdits))

        // Explicit non-destructive edit tools are auto-approved in `.acceptEdits`.
        XCTAssertTrue(AgyACPTransport.shouldAutoApprove(toolKind: "edit", toolTitle: "edit_file", mode: .acceptEdits))
        XCTAssertTrue(AgyACPTransport.shouldAutoApprove(toolKind: "write", toolTitle: "write_file", mode: .acceptEdits))
        XCTAssertTrue(AgyACPTransport.shouldAutoApprove(toolKind: nil, toolTitle: "apply_patch", mode: .acceptEdits))

        // Shared `AgentPermissionMode.isEditOnlyTool` whitelist checks.
        XCTAssertFalse(AgentPermissionMode.isEditOnlyTool("delete_file"))
        XCTAssertFalse(AgentPermissionMode.isEditOnlyTool("file_delete"))
        XCTAssertTrue(AgentPermissionMode.isEditOnlyTool("edit_file"))
        XCTAssertTrue(AgentPermissionMode.isEditOnlyTool("write_to_file"))

        // Codex `.acceptEdits` pairs workspace-write sandbox with explicit on-request approval policy,
        // and global flags remain valid before the `resume` subcommand.
        XCTAssertEqual(
            AgentLauncher.permissionModeArguments(for: "codex", mode: .acceptEdits),
            ["--sandbox", "workspace-write", "--ask-for-approval", "on-request"]
        )
        XCTAssertEqual(
            AgentLauncher.buildManagedLaunchArguments(
                providerId: "codex",
                model: "gpt-5.4",
                cliSessionId: nil,
                resumeSessionId: "codex-99",
                permissionMode: .acceptEdits
            ),
            ["--sandbox", "workspace-write", "--ask-for-approval", "on-request", "-m", "gpt-5.4", "resume", "codex-99"]
        )

        // HookSessionRegistry prunes stale entries older than 7200s when recording new bindings.
        let hookRegistry = HookSessionRegistry()
        let base = Date()
        let stalePayload = Data(#"{"hook_event_name":"SessionStart","session_id":"stale-sid","cwd":"/tmp","pid":55001}"#.utf8)
        let freshPayload = Data(#"{"hook_event_name":"SessionStart","session_id":"fresh-sid","cwd":"/tmp","pid":55002}"#.utf8)
        _ = hookRegistry.ingestClaudeHook(data: stalePayload, now: base.addingTimeInterval(-8000))
        XCTAssertEqual(hookRegistry.allBindings().count, 1)
        _ = hookRegistry.ingestClaudeHook(data: freshPayload, now: base)
        XCTAssertEqual(hookRegistry.allBindings().map(\.sessionId), ["fresh-sid"])
    }
}
