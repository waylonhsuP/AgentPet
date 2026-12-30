import XCTest
import Foundation
@testable import AgentPetCore

final class ChatTests: XCTestCase {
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

    func testChatTranscriptReader() {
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

        // 5. Interactive resume relaunch args (for safe model switching without `/model`)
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

        // 6. SlashCommandGuard blocks crash-prone interactive TUI commands & intercepts `/model`
        XCTAssertEqual(SlashCommandGuard.evaluate("/model"), .routeToModelSwitch(model: nil))
        XCTAssertEqual(SlashCommandGuard.evaluate("/model opus"), .routeToModelSwitch(model: "opus"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/config"), .blockInteractiveTUI(command: "/config"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/mcp"), .blockInteractiveTUI(command: "/mcp"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/clear"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("幫我檢查一下這個檔案"), .allow)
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

    func testAskUserQuestionTranscriptSummary() {
        let line = #"{"type":"assistant","uuid":"u1","message":{"id":"m1","model":"claude-opus-4-6","content":[{"type":"tool_use","id":"t1","name":"AskUserQuestion","input":{"questions":[{"header":"測試","question":"你想測試哪一種？","options":[{"label":"三個都看得到"},{"label":"只看到文字"}]}]}}]}}"#
        let parsed = ChatTranscriptReader.parseClaudeTranscript(lines: [line])
        XCTAssertEqual(parsed.messages.count, 1)
        XCTAssertEqual(parsed.messages[0].role, .tool)
        XCTAssertEqual(parsed.messages[0].toolName, "AskUserQuestion")
        XCTAssertTrue(parsed.messages[0].text.contains("你想測試哪一種？"))
        XCTAssertTrue(parsed.messages[0].text.contains("三個都看得到 / 只看到文字"))
    }

    func testSlashCommandUsageBlock() throws {
        // 1. Full-screen TUI modal slash commands like `/usage` are blocked, while `/skill` & `/skills` remain allowed.
        for cmd in ["/usage", "/stats", "/cost", "/context", "/plugins", "/rewind", "/USAGE"] {
            XCTAssertEqual(SlashCommandGuard.evaluate(cmd), .blockInteractiveTUI(command: cmd.lowercased()))
        }
        XCTAssertEqual(SlashCommandGuard.evaluate("/skill"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("/skills"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("/clear"), .allow)
        XCTAssertEqual(SlashCommandGuard.evaluate("/compact"), .allow)

        // 2. Control API `POST /agents/{pid}/send` rejects `/usage` with 400 while allowing `/skill`.
        let registry = StructuredWorkerRegistry { providerId, _ in
            MockControlWorkerTransport(providerId: providerId, pid: 76001)
        }
        let spawned = try registry.spawnSync(providerId: "claude", directoryPath: "/tmp").get()
        defer { _ = registry.stopSync(pid: spawned.pid, force: true) }
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: registry
            )
        )
        let usageRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/\(spawned.pid)/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "/usage"])
            )
        )
        XCTAssertEqual(usageRes.statusCode, 400)

        let skillRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/\(spawned.pid)/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "/skill"])
            )
        )
        XCTAssertEqual(skillRes.statusCode, 200)
    }

    func testSlashCommandGuardRoutesResumeAndLauncherBuildsResumeArgs() throws {
        // 1. SlashCommandGuard routes /resume and /resume <id> cleanly.
        XCTAssertEqual(SlashCommandGuard.evaluate("/resume"), .routeToSessionResume(sessionId: nil))
        XCTAssertEqual(SlashCommandGuard.evaluate("/resume abc-123"), .routeToSessionResume(sessionId: "abc-123"))
        XCTAssertEqual(SlashCommandGuard.evaluate("/RESUME   xyz-999 "), .routeToSessionResume(sessionId: "xyz-999"))

        // 2. AgentLauncher builds provider-specific Terminal.app resume arguments and quotes shell paths safely.
        XCTAssertEqual(
            AgentLauncher.buildTerminalLaunchArguments(
                providerId: "claude",
                model: "sonnet",
                resumeSessionId: "sess-1111"
            ),
            ["--resume", "sess-1111", "--model", "sonnet"]
        )
        XCTAssertEqual(
            AgentLauncher.buildTerminalLaunchArguments(
                providerId: "codex",
                model: "gpt-5.4",
                resumeSessionId: "codex-2222"
            ),
            ["-m", "gpt-5.4", "resume", "codex-2222"]
        )
        XCTAssertEqual(
            AgentLauncher.buildTerminalLaunchArguments(
                providerId: "agy",
                model: "pro",
                resumeSessionId: "agy-3333"
            ),
            ["--resume", "agy-3333", "--model", "pro"]
        )
        XCTAssertEqual(
            AgentLauncher.shellSingleQuoted("/Users/o'neil/my repo"),
            "'/Users/o'\\''neil/my repo'"
        )

        // 3. Control API `POST /agents/{pid}/send` refuses raw `/resume` injection into structured workers.
        let registry = StructuredWorkerRegistry { providerId, _ in
            MockControlWorkerTransport(providerId: providerId, pid: 78001)
        }
        let spawned = try registry.spawnSync(providerId: "claude", directoryPath: "/tmp").get()
        defer { _ = registry.stopSync(pid: spawned.pid, force: true) }
        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: registry
            )
        )
        let sendRes = control.handle(
            request: .init(
                method: "POST",
                path: "/agents/\(spawned.pid)/send",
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

    func testThinTerminalInjectorNormalizeTtyParseAndMatchTmuxPanes() {
        // 1. normalizeTty handles blanks, missing markers, short names, and full /dev paths.
        XCTAssertEqual(TerminalInputInjector.normalizeTty(""), "")
        XCTAssertEqual(TerminalInputInjector.normalizeTty("   \n"), "")
        XCTAssertEqual(TerminalInputInjector.normalizeTty("?"), "")
        XCTAssertEqual(TerminalInputInjector.normalizeTty("??"), "")
        XCTAssertEqual(TerminalInputInjector.normalizeTty("ttys004"), "/dev/ttys004")
        XCTAssertEqual(TerminalInputInjector.normalizeTty("  ttys012\n"), "/dev/ttys012")
        XCTAssertEqual(TerminalInputInjector.normalizeTty("/dev/ttys007"), "/dev/ttys007")

        // 2. parseTmuxPanes parses valid tab-delimited lines and skips malformed entries.
        let rawTmuxOutput = """
        work\t%1\t1001\t/dev/ttys001
        dev\t%2\t2002\tttys002
        bad-line-without-tabs
        badpid\t%3\tnotanumber\t/dev/ttys003
        ops\t%4\t4004\t/dev/ttys004
        """
        let panes = TerminalInputInjector.parseTmuxPanes(output: rawTmuxOutput)
        XCTAssertEqual(panes.count, 3)
        XCTAssertEqual(
            panes[0],
            TmuxPaneInfo(sessionName: "work", paneId: "%1", panePid: 1001, paneTty: "/dev/ttys001")
        )
        XCTAssertEqual(
            panes[1],
            TmuxPaneInfo(sessionName: "dev", paneId: "%2", panePid: 2002, paneTty: "ttys002")
        )
        XCTAssertEqual(
            panes[2],
            TmuxPaneInfo(sessionName: "ops", paneId: "%4", panePid: 4004, paneTty: "/dev/ttys004")
        )

        // 3. matchTmuxPane prioritizes direct PID -> ancestor PID -> normalized TTY fallback.
        let processTable: [Int32: ProcessTreeNode] = [
            2002: ProcessTreeNode(pid: 2002, ppid: 500, comm: "/bin/zsh", args: "-zsh"),
            2100: ProcessTreeNode(pid: 2100, ppid: 2002, comm: "/usr/local/bin/node", args: "claude"),
            9000: ProcessTreeNode(pid: 9000, ppid: 1, comm: "/usr/local/bin/node", args: "codex")
        ]

        // Direct PID match
        let direct = TerminalInputInjector.matchTmuxPane(
            for: 1001,
            agentTty: "/dev/ttys999",
            panes: panes,
            table: processTable
        )
        XCTAssertEqual(direct?.paneId, "%1")

        // Ancestor PID match (2100 -> parent 2002 which owns pane %2)
        let viaAncestor = TerminalInputInjector.matchTmuxPane(
            for: 2100,
            agentTty: nil,
            panes: panes,
            table: processTable
        )
        XCTAssertEqual(viaAncestor?.paneId, "%2")

        // TTY fallback match (short tty "ttys004" matches "/dev/ttys004" on pane %4)
        let viaTty = TerminalInputInjector.matchTmuxPane(
            for: 9000,
            agentTty: "ttys004",
            panes: panes,
            table: processTable
        )
        XCTAssertEqual(viaTty?.paneId, "%4")

        // Unmatched process & unknown TTY returns nil
        let unmatched = TerminalInputInjector.matchTmuxPane(
            for: 9000,
            agentTty: "??",
            panes: panes,
            table: processTable
        )
        XCTAssertNil(unmatched)

        // 4. Verify QuickTerminalKey cases & ChatDeliveryChannel availability semantics.
        XCTAssertEqual(QuickTerminalKey.allCases, [.enter, .yes, .no, .escape, .ctrlC])
        XCTAssertFalse(ChatDeliveryChannel.unavailable.isAvailable)
        XCTAssertTrue(ChatDeliveryChannel.tmux(paneId: "%2", sessionName: "dev").isAvailable)
        XCTAssertTrue(ChatDeliveryChannel.iTerm2(tty: "/dev/ttys002").isAvailable)
        XCTAssertTrue(ChatDeliveryChannel.appleTerminal(tty: "/dev/ttys002").isAvailable)
    }

}
