import XCTest
import Foundation
@testable import AgentPetCore

final class TransportTests: XCTestCase {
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
                minWaitTimeoutSeconds: 0.5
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
                maxWorkersPerManager: 6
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

        let autoArgs = ClaudeStreamJSONTransport.buildArguments(model: nil, sessionId: "s1", resumeSessionId: nil, permissionMode: .auto)
        XCTAssertEqual(Array(autoArgs.drop { $0 != "--permission-mode" }.prefix(2)), ["--permission-mode", "auto"])
        XCTAssertEqual(AgentLauncher.permissionModeArguments(for: "claude", mode: .auto), ["--permission-mode", "auto"])
        XCTAssertEqual(AgentLauncher.permissionModeArguments(for: "codex", mode: .auto), [])
        XCTAssertFalse(AgentPermissionMode.options(for: "codex").contains(.auto))

        // 2. AgentLaunchRequest preserves requested permissionMode for external Terminal.app launches
        //    and AgentLauncher maps permission modes to CLI flags accurately.
        let terminalReq = AgentLaunchRequest(providerId: "claude", directoryPath: "/tmp", permissionMode: .bypassAll)
        XCTAssertEqual(terminalReq.permissionMode, .bypassAll)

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
            AgentLauncher.buildTerminalLaunchArguments(
                providerId: "codex",
                model: "gpt-5.4",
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
