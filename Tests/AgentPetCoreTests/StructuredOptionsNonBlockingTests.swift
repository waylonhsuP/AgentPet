import XCTest
import Foundation
@testable import AgentPetCore

final class StructuredOptionsNonBlockingTests: XCTestCase {

    // MARK: - 1. Codable Backward Compatibility

    func testApprovalRequestAndOptionCodableBackwardCompatibility() throws {
        // Legacy ApprovalRequest JSON lacking `kind` and `options` must decode with safe defaults.
        let legacyRequestJSON = """
        {
          "id": "legacy-req-1",
          "title": "請求執行 Bash",
          "toolName": "Bash",
          "detail": "Bash: swift test",
          "isInteractive": true
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ApprovalRequest.self, from: Data(legacyRequestJSON.utf8))
        XCTAssertEqual(decodedLegacy.id, "legacy-req-1")
        XCTAssertEqual(decodedLegacy.kind, .permission)
        XCTAssertEqual(decodedLegacy.options, [])
        XCTAssertTrue(decodedLegacy.isInteractive)

        // Legacy ApprovalOption JSON lacking `description` and `isDestructive` must decode safely.
        let legacyOptionJSON = """
        {
          "id": "opt-1",
          "label": "PostgreSQL"
        }
        """
        let decodedOption = try JSONDecoder().decode(ApprovalOption.self, from: Data(legacyOptionJSON.utf8))
        XCTAssertEqual(decodedOption.id, "opt-1")
        XCTAssertEqual(decodedOption.label, "PostgreSQL")
        XCTAssertNil(decodedOption.description)
        XCTAssertFalse(decodedOption.isDestructive)

        // Full structured `.choice` ApprovalRequest roundtrips cleanly.
        let choiceReq = ApprovalRequest(
            id: "choice-42",
            title: "Claude 詢問：Database",
            toolName: "AskUserQuestion",
            detail: "Which database should we use?",
            isInteractive: true,
            kind: .choice,
            options: [
                ApprovalOption(id: "pg", label: "PostgreSQL", description: "Relational with JSONB", isDestructive: false),
                ApprovalOption(id: "drop", label: "Reset DB", description: "Wipes existing tables", isDestructive: true)
            ]
        )
        let encoded = try JSONEncoder().encode(choiceReq)
        let decoded = try JSONDecoder().decode(ApprovalRequest.self, from: encoded)
        XCTAssertEqual(decoded.id, choiceReq.id)
        XCTAssertEqual(decoded.kind, .choice)
        XCTAssertEqual(decoded.options, choiceReq.options)
    }

    // MARK: - 2. Anti-False-Positive Guards

    func testProseBulletsAndUnknownEventsNeverTriggerApproval() throws {
        // 2a. Markdown bulleted/numbered assistant prose mentioning confirm/permission/approval/提問
        // must ONLY emit normal text events, NEVER `.approvalRequired`.
        let markdownReply = """
        請確認以下三個方案：
        1. confirm permission setup
        2. approval workflow refactor
        3. 處理使用者提問與等待確認文件
        """
        let claudeAssistantPayload = try JSONSerialization.data(withJSONObject: [
            "type": "assistant",
            "message": [
                "role": "assistant",
                "content": [
                    ["type": "text", "text": markdownReply] as [String: Any]
                ]
            ] as [String: Any]
        ] as [String: Any])
        let claudeParsed = ClaudeStreamJSONTransport.parseNDJSONLine(String(decoding: claudeAssistantPayload, as: UTF8.self))
        XCTAssertEqual(claudeParsed.events, [.assistantMessage(markdownReply)])
        XCTAssertFalse(claudeParsed.events.contains { if case .approvalRequired = $0 { return true }; return false })

        // 2b. Claude `control_request` without explicit `request_id` or with unknown subtype is ignored.
        let missingIdLine = #"{"type":"control_request","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}"#
        XCTAssertTrue(ClaudeStreamJSONTransport.parseNDJSONLine(missingIdLine).events.isEmpty)

        let unknownSubtypeLine = #"{"type":"control_request","request_id":"req-x","request":{"subtype":"custom_permission_log","message":"Need confirm"}}"#
        XCTAssertTrue(ClaudeStreamJSONTransport.parseNDJSONLine(unknownSubtypeLine).events.isEmpty)

        // 2c. Agy ACP `session/update` prose with numbered options never produces approvalRequired.
        let agyUpdate = AgyACPTransport.parseSessionUpdate([
            "update": [
                "sessionUpdate": "agent_message_chunk",
                "content": ["type": "text", "text": "1. Allow\n2. Deny\nPlease confirm permission"] as [String: Any]
            ] as [String: Any]
        ])
        XCTAssertEqual(agyUpdate, [.assistantDelta("1. Allow\n2. Deny\nPlease confirm permission")])

        // 2d. AgentControlService.isApprovalStatusDetail rejects loose prose and prioritizes pendingApproval != nil.
        XCTAssertFalse(AgentControlService.isApprovalStatusDetail("Please confirm this change"))
        XCTAssertFalse(AgentControlService.isApprovalStatusDetail("Checking permission bits"))
        XCTAssertFalse(AgentControlService.isApprovalStatusDetail("Approval workflow updated"))
        XCTAssertFalse(AgentControlService.isApprovalStatusDetail("Login flow refactored"))
        XCTAssertFalse(AgentControlService.isApprovalStatusDetail("正在回覆使用者提問"))
        XCTAssertFalse(AgentControlService.isApprovalStatusDetail("等待確認 API 規格細節"))
        XCTAssertTrue(AgentControlService.isApprovalStatusDetail("waiting_approval"))
        XCTAssertTrue(AgentControlService.isApprovalStatusDetail("等待確認指令"))
        XCTAssertTrue(AgentControlService.isApprovalStatusDetail("等待確認指令（Bash）"))
        XCTAssertTrue(AgentControlService.isApprovalStatusDetail("等待使用者回答"))
        XCTAssertTrue(AgentControlService.isApprovalStatusDetail(
            "任意狀態文字",
            pendingApproval: ApprovalRequest(id: "req-1", title: "Bash", detail: "ls")
        ))

        // 2e. HookSessionRegistry rejects loose notification_type substrings & prose message matching.
        let hookRegistry = HookSessionRegistry()
        let fuzzyNotif1 = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "custom_permission_info",
            "message": "Claude mentioned permission and approval",
            "session_id": "sid-guard-1",
            "pid": 88001
        ] as [String: Any])
        XCTAssertNil(hookRegistry.ingestClaudeHook(data: fuzzyNotif1).event)

        let fuzzyNotif2 = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "info_banner",
            "message": "Please approve or answer the question",
            "session_id": "sid-guard-1",
            "pid": 88001
        ] as [String: Any])
        XCTAssertNil(hookRegistry.ingestClaudeHook(data: fuzzyNotif2).event)

        // Exact documented notification_type values still map cleanly.
        let exactPermNotif = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "notification_type": "permission_prompt",
            "message": "Run Bash?",
            "session_id": "sid-guard-1",
            "pid": 88001
        ] as [String: Any])
        XCTAssertEqual(hookRegistry.ingestClaudeHook(data: exactPermNotif).event?.state, .waiting)

        // 2f. AgyAgentProvider.evaluateTranscript rejects loose type substrings containing ask_question/approval.
        let now = Date()
        let fuzzyAgyLines = [
            #"{"role":"model","type":"ask_question_notes","content":"Summary of questions"}"#
        ]
        let fuzzySnap1 = AgyAgentProvider.evaluateTranscript(
            lines: fuzzyAgyLines,
            mtime: now.addingTimeInterval(-45),
            now: now
        )
        XCTAssertEqual(fuzzySnap1.state, .idle)

        let fuzzyAgyApproval = [
            #"{"role":"model","type":"approval_audit_log","content":"Audit complete"}"#
        ]
        let fuzzySnap2 = AgyAgentProvider.evaluateTranscript(
            lines: fuzzyAgyApproval,
            mtime: now.addingTimeInterval(-45),
            now: now
        )
        XCTAssertEqual(fuzzySnap2.state, .idle)

        let exactAgyAsk = [
            #"{"role":"model","type":"ask_question","content":"Choose one"}"#
        ]
        let exactSnap = AgyAgentProvider.evaluateTranscript(
            lines: exactAgyAsk,
            mtime: now.addingTimeInterval(-20),
            now: now
        )
        XCTAssertEqual(exactSnap.state, .waiting)
    }

    // MARK: - 3. Claude & Agy Structured Option Mapping + optionId Selection

    func testClaudeAskUserQuestionOptionMappingAndSelectionEndToEnd() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-claude-choice-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let capturedResponseURL = tempDir.appendingPathComponent("claude_choice_response.json")
        let mockScriptURL = tempDir.appendingPathComponent("mock-claude-choice.sh")
        let mockScript = """
        #!/bin/sh
        printf '{"type":"system","subtype":"init","session_id":"choice-sid-1"}\\n'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"user"'*)
              printf '{"type":"control_request","request_id":"req-choice-7","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which database should we use?","header":"Database","options":[{"label":"PostgreSQL","description":"Relational DB"},{"label":"SQLite","description":"Single file"}]}]}}}\\n'
              ;;
            *'"type":"control_response"'*)
              printf '%s\\n' "$line" > "\(capturedResponseURL.path)"
              printf '{"type":"result","subtype":"success","result":"CHOICE-OK","session_id":"choice-sid-1"}\\n'
              ;;
          esac
        done
        """
        try mockScript.write(to: mockScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScriptURL.path)

        // Regular tool whose input happens to have an `options` key must stay `.permission` (never `.choice`).
        let regularToolLine = #"{"type":"control_request","request_id":"req-tool-opt","request":{"subtype":"can_use_tool","tool_name":"CustomMCPTool","input":{"options":[{"label":"verbose"}]}}}"#
        let regularParsed = ClaudeStreamJSONTransport.parseNDJSONLine(regularToolLine)
        if case .approvalRequired(let regularReq) = regularParsed.events.last {
            XCTAssertEqual(regularReq.kind, .permission)
            XCTAssertTrue(regularReq.options.isEmpty)
        } else {
            XCTFail("Expected regular tool permission approvalRequired")
        }

        let registry = StructuredWorkerRegistry { _, _ in
            ClaudeStreamJSONTransport(executableURL: mockScriptURL, permissionMode: .bypassAll)
        }
        let snap = try await registry.spawn(
            providerId: "claude",
            directoryPath: tempDir.path,
            initialPrompt: "Pick DB",
            ownerPid: nil,
            permissionMode: .bypassAll
        )
        defer { _ = registry.stopSync(pid: snap.pid, force: true) }

        // Even under `.bypassAll`, structured `.choice` must NOT be auto-approved.
        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let req = try XCTUnwrap(registry.snapshot(for: snap.pid)?.pendingApproval)
        XCTAssertEqual(req.id, "req-choice-7")
        XCTAssertEqual(req.kind, .choice)
        XCTAssertEqual(req.detail, "Which database should we use?")
        XCTAssertEqual(req.options.map(\.id), ["PostgreSQL", "SQLite"])
        XCTAssertEqual(req.options.map(\.description), ["Relational DB", "Single file"])

        // Selecting optionId "SQLite" sends control_response with updatedInput.answers mapped properly.
        try await registry.respondApproval(pid: snap.pid, requestId: "req-choice-7", optionId: "SQLite")
        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let responseData = try Data(contentsOf: capturedResponseURL)
        let responseJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let outer = try XCTUnwrap(responseJSON["response"] as? [String: Any])
        let inner = try XCTUnwrap(outer["response"] as? [String: Any])
        let updatedInput = try XCTUnwrap(inner["updatedInput"] as? [String: Any])
        let answers = try XCTUnwrap(updatedInput["answers"] as? [String: String])
        XCTAssertEqual(inner["behavior"] as? String, "allow")
        XCTAssertEqual(answers["Which database should we use?"], "SQLite")
        XCTAssertEqual(updatedInput["selectedOptionId"] as? String, "SQLite")
    }

    func testAgyACPOptionMappingAndDirectOptionIdSelectionEndToEnd() async throws {
        // 1. Parser test for multi-option native ACP permission vs choice prompt.
        let permParsed = AgyACPTransport.parsePermissionRequest(params: [
            "toolCall": ["toolCallId": "tc-perm-1", "title": "Run Command", "kind": "execute", "rawInput": ["command": "swift test"] as [String: Any]] as [String: Any],
            "options": [
                ["optionId": "allow-once", "kind": "allow_once", "name": "Allow once"] as [String: Any],
                ["optionId": "allow-always", "kind": "allow_always", "name": "Allow always"] as [String: Any],
                ["optionId": "reject-once", "kind": "reject_once", "name": "Reject", "description": "Abort tool call"] as [String: Any]
            ]
        ])
        XCTAssertEqual(permParsed.request.kind, .permission)
        XCTAssertEqual(permParsed.request.options.map(\.id), ["allow-once", "allow-always", "reject-once"])
        XCTAssertEqual(permParsed.request.options.map(\.isDestructive), [false, false, true])
        XCTAssertEqual(permParsed.request.options.last?.description, "Abort tool call")

        let choiceParsed = AgyACPTransport.parsePermissionRequest(params: [
            "toolCall": ["toolCallId": "tc-choice-1", "title": "Target Branch", "rawInput": ["question": "Deploy to which env?"] as [String: Any]] as [String: Any],
            "options": [
                ["optionId": "env-staging", "name": "Staging", "description": "Safe pre-prod"] as [String: Any],
                ["optionId": "env-prod", "name": "Production", "description": "Live traffic", "isDestructive": true] as [String: Any]
            ]
        ])
        XCTAssertEqual(choiceParsed.request.kind, .choice)
        XCTAssertEqual(choiceParsed.request.detail, "Deploy to which env?")
        XCTAssertEqual(choiceParsed.request.options.map(\.id), ["env-staging", "env-prod"])
        XCTAssertEqual(choiceParsed.request.options.map(\.isDestructive), [false, true])

        // 2. End-to-end mock ACP server verifying exact `optionId` returned over JSON-RPC.
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-acp-opt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let capturedResponseURL = tempDir.appendingPathComponent("acp_opt_response.json")
        let mockAgyURL = tempDir.appendingPathComponent("mock-agy-options.sh")
        let mockAgyScript = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}\\n'
              ;;
            *'"method":"session/new"'*)
              printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-opt-sid"}}\\n'
              ;;
            *'"method":"session/prompt"'*)
              printf '{"jsonrpc":"2.0","method":"session/request_permission","id":501,"params":{"toolCall":{"toolCallId":"tc-opt-501","title":"Run Build","kind":"execute"},"options":[{"optionId":"opt-once","kind":"allow_once","name":"Allow once"},{"optionId":"opt-always","kind":"allow_always","name":"Allow always"},{"optionId":"opt-deny","kind":"reject_once","name":"Deny"}]}}\\n'
              ;;
            *'"opt-always"'*)
              printf '%s\\n' "$line" > "\(capturedResponseURL.path)"
              printf '{"jsonrpc":"2.0","id":3,"result":{"result":"ACP-OPTION-OK"}}\\n'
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
            initialPrompt: "Build it",
            ownerPid: nil
        )
        defer { _ = registry.stopSync(pid: snap.pid, force: true) }

        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.pendingApproval == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let pending = try XCTUnwrap(registry.snapshot(for: snap.pid)?.pendingApproval)
        XCTAssertEqual(pending.options.map(\.id), ["opt-once", "opt-always", "opt-deny"])

        try await registry.respondApproval(pid: snap.pid, requestId: "tc-opt-501", optionId: "opt-always")
        for _ in 0..<40 where registry.snapshot(for: snap.pid)?.state != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let captured = try String(contentsOf: capturedResponseURL, encoding: .utf8)
        XCTAssertTrue(captured.contains(#""optionId":"opt-always""#))
        XCTAssertEqual(registry.snapshot(for: snap.pid)?.state, .idle)
    }

    // MARK: - 4. Non-Blocking Chat, Dismiss & Anti-Residue Auto-Cleanup

    @MainActor
    func testNonBlockingSendDismissAndStaleApprovalAutoCleanup() async throws {
        final class MockInteractiveTransport: AgentWorkerTransport, @unchecked Sendable {
            let providerId = "claude"
            let pid: Int32?
            let sessionId: String? = "sess-nb-1"
            let events: AsyncStream<WorkerEvent>
            private let continuation: AsyncStream<WorkerEvent>.Continuation
            private let lock = NSLock()
            private var _sentPrompts: [String] = []
            private var _selectedOptionIds: [(String, String)] = []

            var sentPrompts: [String] { lock.withLock { _sentPrompts } }
            var selectedOptionIds: [(String, String)] { lock.withLock { _selectedOptionIds } }

            init(pid: Int32) {
                self.pid = pid
                var cap: AsyncStream<WorkerEvent>.Continuation!
                self.events = AsyncStream<WorkerEvent> { cap = $0 }
                self.continuation = cap
            }

            func emit(_ event: WorkerEvent) { continuation.yield(event) }
            func start(cwd: String, model: String?, initialPrompt: String?) async throws { continuation.yield(.stateChanged(.idle)) }
            func send(prompt: String) async throws { lock.withLock { _sentPrompts.append(prompt) } }
            func respondApproval(requestId: String, allow: Bool) async throws {}
            func respondApproval(requestId: String, optionId: String) async throws {
                lock.withLock { _selectedOptionIds.append((requestId, optionId)) }
            }
            func stop(force: Bool) async throws { continuation.finish() }
        }

        let pid: Int32 = 97501
        let transport = MockInteractiveTransport(pid: pid)
        let registry = StructuredWorkerRegistry { _, _ in transport }
        let snap = try await registry.spawn(providerId: "claude", directoryPath: "/tmp")
        defer { _ = registry.stopSync(pid: pid, force: true) }

        let store = AgentChatSessionStore(
            agent: snap.toAgentInstance(),
            structuredRegistry: registry,
            enableAutoRefresh: false
        )
        defer { store.stop() }

        // 1. Emit an interactive choice card; sending a message MUST NOT be blocked.
        let req1 = ApprovalRequest(
            id: "req-nb-1",
            title: "Claude 詢問：Option",
            toolName: "AskUserQuestion",
            detail: "Choose A or B",
            isInteractive: true,
            kind: .choice,
            options: [
                ApprovalOption(id: "opt-a", label: "Option A"),
                ApprovalOption(id: "opt-b", label: "Option B")
            ]
        )
        transport.emit(.approvalRequired(req1))
        for _ in 0..<20 where store.pendingApproval?.id != "req-nb-1" {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncFromStructuredWorker()
        }
        XCTAssertEqual(store.pendingApproval?.id, "req-nb-1")

        // Sending while a `.choice` card is visible must succeed AND auto-dismiss the choice card!
        store.sendMessage("Actually do C instead")
        XCTAssertNil(store.pendingApproval)
        XCTAssertEqual(store.pendingApprovalCount, 0)
        XCTAssertNil(registry.snapshot(for: pid)?.pendingApproval)
        for _ in 0..<20 where transport.sentPrompts.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(transport.sentPrompts, ["Actually do C instead"])

        // 2. Sending while a non-interactive card is visible also auto-dismisses it.
        let nonInteractiveReq = ApprovalRequest(
            id: "denial-send-1",
            title: "權限受阻（Write）",
            toolName: "Write",
            detail: "Write: notes.md",
            isInteractive: false
        )
        transport.emit(.approvalRequired(nonInteractiveReq))
        for _ in 0..<20 where store.pendingApproval?.id != "denial-send-1" {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncFromStructuredWorker()
        }
        XCTAssertEqual(store.pendingApproval?.id, "denial-send-1")
        store.sendMessage("Retry after changing permission mode")
        XCTAssertNil(store.pendingApproval)
        XCTAssertNil(registry.snapshot(for: pid)?.pendingApproval)

        // 3. A brand-new active interactive `.permission` requestId still displays normally,
        // is NOT cleared by streaming text, and CAN be dismissed explicitly via `dismissPendingApproval()`.
        let req2 = ApprovalRequest(
            id: "req-nb-2",
            title: "請求執行 Bash",
            toolName: "Bash",
            detail: "Bash: echo hello",
            isInteractive: true
        )
        transport.emit(.approvalRequired(req2))
        for _ in 0..<20 where store.pendingApproval?.id != "req-nb-2" {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncFromStructuredWorker()
        }
        XCTAssertEqual(store.pendingApproval?.id, "req-nb-2")

        // Streaming delta while interactive req-nb-2 is still active in registry must NOT erase req-nb-2.
        transport.emit(.assistantDelta("Still waiting..."))
        try await Task.sleep(nanoseconds: 60_000_000)
        store.syncStreamingDeltaFromStructuredWorker()
        store.syncFromStructuredWorker()
        XCTAssertEqual(store.pendingApproval?.id, "req-nb-2")

        store.dismissPendingApproval()
        XCTAssertNil(store.pendingApproval)
        XCTAssertEqual(store.pendingApprovalCount, 0)
        XCTAssertNil(registry.snapshot(for: pid)?.pendingApproval)

        // 4. Stale non-interactive denial card IS auto-cleared when new streamingText arrives.
        let staleDenial = ApprovalRequest(
            id: "denial-old-1",
            title: "權限受阻（Bash）",
            toolName: "Bash",
            detail: "Bash: rm -rf tmp",
            isInteractive: false
        )
        transport.emit(.approvalRequired(staleDenial))
        for _ in 0..<20 where store.pendingApproval?.id != "denial-old-1" {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncFromStructuredWorker()
        }
        XCTAssertEqual(store.pendingApproval?.id, "denial-old-1")

        transport.emit(.assistantDelta("Starting fresh reply..."))
        for _ in 0..<20 where store.pendingApproval != nil {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncStreamingDeltaFromStructuredWorker()
            store.syncFromStructuredWorker()
        }
        XCTAssertNil(store.pendingApproval)

        // 5. Turn returning to `.idle` with no active requestId clears any residual approval state.
        let req3 = ApprovalRequest(id: "req-nb-3", title: "Temp", detail: "Temp", isInteractive: true)
        transport.emit(.approvalRequired(req3))
        for _ in 0..<20 where store.pendingApproval?.id != "req-nb-3" {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncFromStructuredWorker()
        }
        XCTAssertEqual(store.pendingApproval?.id, "req-nb-3")

        // Simulate a snapshot returning to `.idle` with empty pendingApprovals (no active requestId).
        let idleSnap = StructuredWorkerSnapshot(
            pid: pid,
            sessionId: "ap-worker-\(pid)",
            cliSessionId: "sess-nb-1",
            transcriptPath: nil,
            providerId: "claude",
            cwd: "/tmp",
            model: nil,
            ownerPid: nil,
            permissionMode: .ask,
            startedAt: Date(),
            state: .idle,
            statusDetail: "回合完成，等待輸入",
            lastActivity: Date(),
            messages: [],
            streamingText: "",
            pendingApprovals: [],
            exited: false,
            exitCode: nil
        )
        store.applyStructuredSnapshot(idleSnap)
        XCTAssertNil(store.pendingApproval)
        XCTAssertEqual(store.pendingApprovalCount, 0)

        // 6. Selecting a structured option via AgentChatSessionStore forwards the exact optionId.
        let choiceReq = ApprovalRequest(
            id: "req-nb-choice",
            title: "Claude 詢問：Mode",
            toolName: "AskUserQuestion",
            detail: "Pick mode",
            isInteractive: true,
            kind: .choice,
            options: [
                ApprovalOption(id: "fast", label: "Fast"),
                ApprovalOption(id: "safe", label: "Safe")
            ]
        )
        transport.emit(.approvalRequired(choiceReq))
        for _ in 0..<20 where store.pendingApproval?.id != "req-nb-choice" {
            try await Task.sleep(nanoseconds: 25_000_000)
            store.syncFromStructuredWorker()
        }
        store.respondApproval(optionId: "safe")
        for _ in 0..<20 where transport.selectedOptionIds.isEmpty || store.pendingApproval != nil {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(transport.selectedOptionIds.first?.0, "req-nb-choice")
        XCTAssertEqual(transport.selectedOptionIds.first?.1, "safe")
        XCTAssertNil(store.pendingApproval)
    }
}
