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

        // 3. Assistant ended turn 25s ago -> waiting for next user prompt
        let endTurnLines = [
            #"{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done!"}]}}"#
        ]
        let s3 = ClaudeAgentProvider.evaluateTranscript(
            lines: endTurnLines,
            mtime: now.addingTimeInterval(-25),
            now: now
        )
        XCTAssertEqual(s3.state, .waiting)

        // 4. Assistant ended turn 5 minutes ago -> idle
        let s4 = ClaudeAgentProvider.evaluateTranscript(
            lines: endTurnLines,
            mtime: now.addingTimeInterval(-300),
            now: now
        )
        XCTAssertEqual(s4.state, .idle)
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

        // 3. Old model output 6 minutes ago -> idle
        let idleLines = [
            #"{"role":"model","content":"All finished."}"#
        ]
        let s3 = AgyAgentProvider.evaluateTranscript(
            lines: idleLines,
            mtime: now.addingTimeInterval(-360),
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
}
