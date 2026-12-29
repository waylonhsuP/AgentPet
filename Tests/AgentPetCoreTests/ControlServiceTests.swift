import XCTest
import Foundation
@testable import AgentPetCore

/// Lightweight in-memory mock `AgentWorkerTransport` for unit-testing `AgentControlService`
/// and `StructuredWorkerRegistry` without spawning real CLI processes.
final class MockControlWorkerTransport: AgentWorkerTransport, @unchecked Sendable {
    let providerId: String
    private let assignedPid: Int32
    private let assignedSessionId: String?
    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private var sentPromptsList: [String] = []
    private let continuation: AsyncStream<WorkerEvent>.Continuation
    let events: AsyncStream<WorkerEvent>
    var onStartEmit: (@Sendable (AsyncStream<WorkerEvent>.Continuation) -> Void)?
    var onStop: (@Sendable (Int32, Bool) -> Void)?

    var pid: Int32? {
        lock.withLock { started ? assignedPid : nil }
    }

    var sessionId: String? {
        assignedSessionId
    }

    var sentPrompts: [String] {
        lock.withLock { sentPromptsList }
    }

    init(
        providerId: String = "claude",
        pid: Int32,
        sessionId: String? = nil,
        onStartEmit: (@Sendable (AsyncStream<WorkerEvent>.Continuation) -> Void)? = nil,
        onStop: (@Sendable (Int32, Bool) -> Void)? = nil
    ) {
        self.providerId = providerId
        self.assignedPid = pid
        self.assignedSessionId = sessionId
        self.onStartEmit = onStartEmit
        self.onStop = onStop
        var captured: AsyncStream<WorkerEvent>.Continuation!
        self.events = AsyncStream<WorkerEvent> { cont in
            captured = cont
        }
        self.continuation = captured
    }

    func emit(_ event: WorkerEvent) {
        continuation.yield(event)
    }

    func finishEvents() {
        continuation.finish()
    }

    func start(cwd: String, model: String?, initialPrompt: String?) async throws {
        lock.withLock { started = true }
        if let sid = assignedSessionId {
            continuation.yield(.sessionReady(sessionId: sid, transcriptPath: nil))
        }
        onStartEmit?(continuation)
    }

    func send(prompt: String) async throws {
        lock.withLock { sentPromptsList.append(prompt) }
    }

    func respondApproval(requestId: String, allow: Bool) async throws {}

    func stop(force: Bool) async throws {
        let shouldNotify: Bool = lock.withLock {
            if stopped { return false }
            stopped = true
            return true
        }
        if shouldNotify {
            onStop?(assignedPid, force)
            continuation.yield(.exited(exitCode: 0))
            continuation.finish()
        }
    }
}

final class ControlServiceTests: XCTestCase {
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

    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return predicate()
    }

    func testControlServerAuthTokenPermissionsAndHealthCompatibility() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-ctrl-auth-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let tokenPath = tempDir.appendingPathComponent("control.token").path
        let workerPid: Int32 = 42424
        let transport = MockControlWorkerTransport(providerId: "claude", pid: workerPid, sessionId: "sess-auth-1")
        let registry = StructuredWorkerRegistry { _, _ in transport }
        let spawnRes = registry.spawnSync(
            providerId: "claude",
            directoryPath: tempDir.path,
            initialPrompt: "Editing HookServer.swift"
        )
        _ = try spawnRes.get()
        defer { _ = registry.stopSync(pid: workerPid, force: true) }

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                isProcessAlive: { $0 == workerPid },
                structuredRegistry: registry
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
        XCTAssertEqual(agents[0]["pid"] as? Int, Int(workerPid))
        XCTAssertEqual(agents[0]["providerId"] as? String, "claude")
        XCTAssertEqual(agents[0]["state"] as? String, "working")
        XCTAssertEqual(agents[0]["isManagedPTY"] as? Bool, true)
        XCTAssertEqual(agents[0]["transportMode"] as? String, "structured")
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
            func all() -> [Int32] {
                lock.lock(); defer { lock.unlock() }; return terminatedPids
            }
        }

        let tracker = TerminateTracker()
        let managedPid: Int32 = 77777
        let registry = StructuredWorkerRegistry { providerId, _ in
            MockControlWorkerTransport(providerId: providerId, pid: managedPid) { pid, _ in
                tracker.record(pid)
            }
        }
        _ = try registry.spawnSync(providerId: "claude", directoryPath: "/tmp").get()

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: registry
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
        XCTAssertTrue(tracker.all().isEmpty)

        // AgentPet-managed structured worker PID -> 200 OK, stop called once.
        let managedRes = try sendLocalHTTPRequest(port: server.boundHTTPPort, method: "DELETE", path: "/agents/\(managedPid)", headers: auth)
        XCTAssertEqual(managedRes.statusCode, 200)
        XCTAssertEqual(tracker.all(), [managedPid])
    }

    func testControlServerWaitReturnsEarlyOnIdleAndExit() throws {
        let workerPid: Int32 = 51001
        let transport = MockControlWorkerTransport(providerId: "codex", pid: workerPid, sessionId: "sess-1")
        let registry = StructuredWorkerRegistry { _, _ in transport }
        _ = try registry.spawnSync(
            providerId: "codex",
            directoryPath: "/tmp",
            initialPrompt: "Run tests"
        ).get()
        defer { _ = registry.stopSync(pid: workerPid, force: true) }

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                isProcessAlive: { $0 == workerPid },
                structuredRegistry: registry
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
            transport.emit(.turnCompleted(result: "All unit tests passed."))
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

        // 2. Approval request returns waiting_approval immediately (Human-in-the-Loop).
        transport.emit(.stateChanged(.working))
        let approval = ApprovalRequest(id: "req-wait-1", title: "Bash", toolName: "Bash", detail: "rm -rf /tmp/demo")
        transport.emit(.approvalRequired(approval))
        XCTAssertTrue(waitUntil { registry.snapshot(for: workerPid)?.isWaitingApproval == true })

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

        // 3. Process exit after 0.25s via POST /agents/{pid}/wait must return early with reason="exited".
        _ = registry.respondApprovalSync(pid: workerPid, requestId: "req-wait-1", allow: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            transport.emit(.exited(exitCode: 0))
            transport.finishEvents()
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
    }

    func testControlServerSpawnSafetySendGuardsAndLargeOutputWriteAll() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-ctrl-misc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Spawn returns 429 when maxWorkersPerManager (6) is reached for the calling manager.
        let managerPid: Int32 = 50001
        final class PidCounter: @unchecked Sendable {
            private let lock = NSLock()
            var next: Int32 = 60000
            func alloc() -> Int32 { lock.lock(); defer { lock.unlock() }; let v = next; next += 1; return v }
        }
        let pidCounter = PidCounter()
        let cappedRegistry = StructuredWorkerRegistry { providerId, _ in
            MockControlWorkerTransport(providerId: providerId, pid: pidCounter.alloc())
        }
        for _ in 0..<6 {
            _ = try cappedRegistry.spawnSync(providerId: "claude", directoryPath: tempDir.path, ownerPid: managerPid).get()
        }
        let cappedControl = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: cappedRegistry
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

        // 2. Send blocks self-send (callerPid match) and blocks send while waiting_approval (409).
        let approvalTransport = MockControlWorkerTransport(providerId: "claude", pid: 61001)
        let approvalRegistry = StructuredWorkerRegistry { _, _ in approvalTransport }
        _ = try approvalRegistry.spawnSync(providerId: "claude", directoryPath: tempDir.path).get()
        approvalTransport.emit(.approvalRequired(ApprovalRequest(id: "req-guard-1", title: "Bash", toolName: "Bash", detail: "echo hi")))
        XCTAssertTrue(waitUntil { approvalRegistry.snapshot(for: 61001)?.isWaitingApproval == true })

        let guardControl = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                structuredRegistry: approvalRegistry
            )
        )
        let selfSendRes = guardControl.handle(
            request: .init(
                method: "POST",
                path: "/agents/61001/send",
                headers: ["x-agentpet-caller-pid": "61001"],
                body: try JSONSerialization.data(withJSONObject: ["text": "hello"])
            )
        )
        XCTAssertEqual(selfSendRes.statusCode, 403)

        let approvalSendRes = guardControl.handle(
            request: .init(
                method: "POST",
                path: "/agents/61001/send",
                body: try JSONSerialization.data(withJSONObject: ["text": "1"])
            )
        )
        XCTAssertEqual(approvalSendRes.statusCode, 409)
        XCTAssertTrue(approvalTransport.sentPrompts.isEmpty)

        // 3. GET /agents/{pid}/output streams >150KB response over real TCP socket (verifies writeAll loop & query parsing).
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
                loadHistory: { _, limit in
                    let count = max(limit, 5)
                    let msgs = (0..<count).map { idx in
                        ChatMessage(role: .assistant, text: idx == count - 1 ? hugeText : "msg-\(idx)")
                    }
                    return ChatSessionHistory(sessionId: "sess-big", transcriptPath: nil, messages: msgs, currentModel: "sonnet")
                },
                structuredRegistry: StructuredWorkerRegistry()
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
            path: "/agents/62001/output?limit=2",
            headers: ["Authorization": "Bearer test-large-token"]
        )
        XCTAssertEqual(outRes.statusCode, 200)
        XCTAssertGreaterThan(outRes.body.count, 150_000)
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: outRes.body) as? [String: Any])
        let msgs = try XCTUnwrap(outJSON["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs.count, 2)
    }

    func testControlServerPerManagerQuotaManualUnlimitedAndCrossManagerDeleteProtection() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("agentpet-ctrl-quota-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        final class MockFactoryState: @unchecked Sendable {
            private let lock = NSLock()
            var nextPid: Int32 = 71000
            var terminatedPids: [Int32] = []

            func allocPid() -> Int32 {
                lock.lock(); defer { lock.unlock() }
                let pid = nextPid
                nextPid += 1
                return pid
            }

            func recordTerminated(_ pid: Int32) {
                lock.lock(); terminatedPids.append(pid); lock.unlock()
            }

            func getTerminated() -> [Int32] {
                lock.lock(); defer { lock.unlock() }; return terminatedPids
            }
        }

        let factoryState = MockFactoryState()
        let registry = StructuredWorkerRegistry { providerId, _ in
            let pid = factoryState.allocPid()
            return MockControlWorkerTransport(providerId: providerId, pid: pid) { stoppedPid, _ in
                factoryState.recordTerminated(stoppedPid)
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

        // Seed 10 manually launched UI agents (ownerPid == nil) — must NEVER count toward any manager's 6-worker quota.
        var manualPids: [Int32] = []
        for idx in 0..<10 {
            let snap = try registry.spawnSync(
                providerId: "claude",
                directoryPath: tempDir.path,
                ownerPid: nil
            ).get()
            manualPids.append(snap.pid)
            XCTAssertEqual(registry.activeSessionSummaries().count, idx + 1)
        }
        let manualSessionPid = try XCTUnwrap(manualPids.first)

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [managerAAgent, managerBAgent] },
                isProcessAlive: { registry.isStructuredWorker(pid: $0) || $0 == managerAPid || $0 == managerBPid },
                resolveAncestors: { caller in
                    if caller == managerAMcpPid { return [10050, managerAPid] }
                    if caller == managerBMcpPid { return [managerBPid] }
                    return []
                },
                structuredRegistry: registry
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
        XCTAssertTrue(factoryState.getTerminated().isEmpty)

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
        XCTAssertEqual(factoryState.getTerminated(), [managerAWorkers[0]])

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

    func testControlServerReadOutputReconcilesLiveStateAndDeleteEvictsImmediately() throws {
        let managerPid: Int32 = 10001
        let workerPid: Int32 = 75001
        let workerUUID = "33333333-3333-4333-8333-333333333333"

        final class RemovedBox: @unchecked Sendable {
            private let lock = NSLock()
            var removedPids: [Int32] = []
            func recordRemoved(_ pid: Int32) { lock.lock(); removedPids.append(pid); lock.unlock() }
            func getRemoved() -> [Int32] { lock.lock(); defer { lock.unlock() }; return removedPids }
        }

        let removed = RemovedBox()
        let transport = MockControlWorkerTransport(providerId: "claude", pid: workerPid, sessionId: workerUUID)
        let registry = StructuredWorkerRegistry { _, _ in transport }
        _ = try registry.spawnSync(
            providerId: "claude",
            directoryPath: "/tmp",
            initialPrompt: "Say SEND-OK",
            ownerPid: managerPid
        ).get()
        transport.emit(.turnCompleted(result: "SEND-OK"))
        XCTAssertTrue(waitUntil { registry.snapshot(for: workerPid)?.state == .idle })

        let staleWorkingAgent = AgentInstance(
            pid: workerPid,
            providerId: "claude",
            cliDisplayName: "Claude Code",
            theme: .claude,
            cwd: "/tmp",
            projectLabel: "tmp",
            state: .working,
            statusDetail: "Stale working state",
            statusSource: "claude-log",
            lastActivity: Date(),
            launchArgs: "claude"
        )

        let control = AgentControlService(
            dependencies: .init(
                // Intentionally keep returning staleWorkingAgent even after DELETE to verify immediate eviction.
                listMonitorAgents: { [staleWorkingAgent] },
                onAgentTerminated: { removed.recordRemoved($0) },
                structuredRegistry: registry
            )
        )

        // 1. GET /agents/{pid}/output returns structured idle state, worker sessionId, and assistant reply.
        let outRes = control.handle(
            request: .init(
                method: "GET",
                path: "/agents/\(workerPid)/output",
                queryItems: ["limit": "10"],
                body: Data()
            )
        )
        XCTAssertEqual(outRes.statusCode, 200)
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: outRes.body) as? [String: Any])
        XCTAssertEqual(outJSON["state"] as? String, "idle")
        XCTAssertEqual(outJSON["sessionId"] as? String, workerUUID)
        let messages = try XCTUnwrap(outJSON["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.last?["text"] as? String, "SEND-OK")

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
        XCTAssertEqual(removed.getRemoved(), [workerPid])

        let listAfterDelete = control.handle(request: .init(method: "GET", path: "/agents", body: Data()))
        XCTAssertEqual(listAfterDelete.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listAfterDelete.body) as? [String: Any])
        let agentsAfterDelete = try XCTUnwrap(listJSON["agents"] as? [[String: Any]])
        XCTAssertFalse(agentsAfterDelete.contains { ($0["pid"] as? Int) == Int(workerPid) })
    }

    func testControlServerWaitingApprovalStateConsistentAcrossAllEndpoints() throws {
        let workerPid: Int32 = 78001
        let transport = MockControlWorkerTransport(providerId: "claude", pid: workerPid, sessionId: "sess-wait-consistent")
        let registry = StructuredWorkerRegistry { _, _ in transport }
        _ = try registry.spawnSync(providerId: "claude", directoryPath: "/tmp").get()
        defer { _ = registry.stopSync(pid: workerPid, force: true) }

        let approval = ApprovalRequest(id: "req-consistent-1", title: "Bash", toolName: "Bash", detail: "rm -rf /tmp/demo")
        transport.emit(.approvalRequired(approval))
        XCTAssertTrue(waitUntil { registry.snapshot(for: workerPid)?.isWaitingApproval == true })

        let control = AgentControlService(
            dependencies: .init(
                listMonitorAgents: { [] },
                isProcessAlive: { $0 == workerPid },
                structuredRegistry: registry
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
}
