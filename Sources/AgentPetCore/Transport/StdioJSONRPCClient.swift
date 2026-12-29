import Foundation

/// Sendable wrapper for dynamic JSON payloads (`[String: Any]`, `String`, `Int`, etc.)
/// passed across Swift 5.9 concurrency boundaries without third-party dependencies.
public struct JSONValueBox: @unchecked Sendable {
    public let rawValue: Any

    public init(_ rawValue: Any) {
        self.rawValue = rawValue
    }

    public var dictionary: [String: Any]? { rawValue as? [String: Any] }
    public var array: [Any]? { rawValue as? [Any] }
    public var string: String? { rawValue as? String }
    public var int: Int? { rawValue as? Int }

    public var idKey: String {
        if let s = rawValue as? String { return "s:\(s)" }
        if let n = rawValue as? NSNumber { return "n:\(n.stringValue)" }
        return "\(rawValue)"
    }
}

/// Zero-dependency JSON-RPC 2.0 over stdio (NDJSON) client shared by `CodexAppServerTransport`
/// (`codex app-server`) and `AgyACPTransport` (`agy acp`), composed on top of `NDJSONSubprocess`.
public final class StdioJSONRPCClient: @unchecked Sendable {
    private let lock = NSLock()
    private let subprocess = NDJSONSubprocess()

    private var _stopped = false
    private var nextId: Int = 1
    private var pendingRequests: [String: CheckedContinuation<JSONValueBox, Error>] = [:]

    public var onNotification: (@Sendable (_ method: String, _ params: JSONValueBox) -> Void)?
    public var onServerRequest: (@Sendable (_ id: JSONValueBox, _ method: String, _ params: JSONValueBox) -> Void)?
    public var onExit: (@Sendable (_ exitCode: Int32) -> Void)?

    public var pid: Int32? { subprocess.pid }

    public var isRunning: Bool {
        let stopped = lock.withLock { _stopped }
        return !stopped && subprocess.isRunning
    }

    public var recentStderr: String { subprocess.recentStderr }

    public var pendingRequestCount: Int {
        lock.withLock { pendingRequests.count }
    }

    public init() {}

    deinit {
        failAllPending(with: WorkerTransportError.alreadyStopped)
    }

    public func start(executableURL: URL, arguments: [String], cwd: String) throws {
        lock.withLock { _stopped = false }

        try subprocess.start(
            executableURL: executableURL,
            arguments: arguments,
            cwd: cwd,
            label: executableURL.lastPathComponent,
            onLine: { [weak self] line in
                self?.handleIncomingLine(line)
            },
            onExit: { [weak self] code in
                guard let self else { return }
                let exitCallback = self.lock.withLock { () -> (@Sendable (Int32) -> Void)? in
                    self._stopped = true
                    return self.onExit
                }
                self.failAllPending(with: WorkerTransportError.alreadyStopped)
                exitCallback?(code)
            }
        )
    }

    public func sendRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval = 30.0
    ) async throws -> JSONValueBox {
        let (reqId, key): (Int, String) = try lock.withLock {
            guard !_stopped, subprocess.isRunning else {
                throw WorkerTransportError.alreadyStopped
            }
            let id = nextId
            nextId += 1
            return (id, JSONValueBox(id).idKey)
        }

        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": params
        ]

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValueBox, Error>) in
                let immediateError: Error? = lock.withLock {
                    if _stopped { return WorkerTransportError.alreadyStopped }
                    if Task.isCancelled { return CancellationError() }
                    pendingRequests[key] = cont
                    return nil
                }
                if let immediateError {
                    cont.resume(throwing: immediateError)
                    return
                }

                do {
                    try subprocess.writeJSONLine(envelope, errorLabel: "JSON-RPC stdin")
                } catch {
                    let removed = lock.withLock { pendingRequests.removeValue(forKey: key) }
                    removed?.resume(throwing: error)
                    return
                }

                if timeout > 0 {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                        guard let self else { return }
                        let timedOut = self.lock.withLock { self.pendingRequests.removeValue(forKey: key) }
                        timedOut?.resume(throwing: WorkerTransportError.timeout("\(method) 逾時（\(Int(timeout))s）"))
                    }
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let cancelled = self.lock.withLock { self.pendingRequests.removeValue(forKey: key) }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    public func sendNotification(method: String, params: [String: Any] = [:]) throws {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        try subprocess.writeJSONLine(envelope, errorLabel: "JSON-RPC stdin")
    }

    public func sendResultResponse(id: JSONValueBox, result: [String: Any]) throws {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id.rawValue,
            "result": result
        ]
        try subprocess.writeJSONLine(envelope, errorLabel: "JSON-RPC stdin")
    }

    public func sendErrorResponse(id: JSONValueBox, code: Int, message: String) throws {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id.rawValue,
            "error": [
                "code": code,
                "message": message
            ] as [String: Any]
        ]
        try subprocess.writeJSONLine(envelope, errorLabel: "JSON-RPC stdin")
    }

    public func stop(force: Bool) async {
        lock.withLock { _stopped = true }
        failAllPending(with: WorkerTransportError.alreadyStopped)
        await subprocess.stop(force: force)
    }

    // MARK: - JSON-RPC Framing

    private func handleIncomingLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        let hasMethod = (json["method"] as? String) != nil
        let rawId = json["id"]
        let hasId = rawId != nil && !(rawId is NSNull)

        if hasMethod && !hasId {
            let method = (json["method"] as? String) ?? ""
            let params = JSONValueBox(json["params"] ?? ([String: Any]()))
            let handler = lock.withLock { onNotification }
            handler?(method, params)
            return
        }

        if hasMethod && hasId, let rawId {
            let method = (json["method"] as? String) ?? ""
            let params = JSONValueBox(json["params"] ?? ([String: Any]()))
            let handler = lock.withLock { onServerRequest }
            handler?(JSONValueBox(rawId), method, params)
            return
        }

        if hasId, let rawId {
            let key = JSONValueBox(rawId).idKey
            let cont = lock.withLock { pendingRequests.removeValue(forKey: key) }
            guard let cont else { return }

            if let errDict = json["error"] as? [String: Any] {
                let msg = (errDict["message"] as? String) ?? "JSON-RPC error"
                cont.resume(throwing: WorkerTransportError.protocolError(msg))
            } else {
                cont.resume(returning: JSONValueBox(json["result"] ?? ([String: Any]())))
            }
        }
    }

    private func failAllPending(with error: Error) {
        let pending = lock.withLock { () -> [CheckedContinuation<JSONValueBox, Error>] in
            let all = Array(pendingRequests.values)
            pendingRequests.removeAll()
            return all
        }
        for cont in pending {
            cont.resume(throwing: error)
        }
    }
}
