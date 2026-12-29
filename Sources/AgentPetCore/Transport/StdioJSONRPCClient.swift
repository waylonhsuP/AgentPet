import Foundation
import Darwin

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
/// (`codex app-server`) and `AgyACPTransport` (`agy acp`).
public final class StdioJSONRPCClient: @unchecked Sendable {
    private static let maxStdoutBufferBytes = 4 * 1024 * 1024

    private let lock = NSLock()
    private let writeLock = NSLock()
    private let stdoutReadLock = NSLock()

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var _pid: Int32?
    private var _stopped = false
    private var stdoutDrained = false
    private var nextId: Int = 1
    private var stdoutBuffer = Data()
    private var stderrTail = ""
    private var pendingRequests: [String: CheckedContinuation<JSONValueBox, Error>] = [:]

    public var onNotification: (@Sendable (_ method: String, _ params: JSONValueBox) -> Void)?
    public var onServerRequest: (@Sendable (_ id: JSONValueBox, _ method: String, _ params: JSONValueBox) -> Void)?
    public var onExit: (@Sendable (_ exitCode: Int32) -> Void)?

    public var pid: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return _pid
    }

    public var isRunning: Bool {
        lock.lock()
        let running = !_stopped && (process?.isRunning == true)
        lock.unlock()
        return running
    }

    public var recentStderr: String {
        lock.lock()
        defer { lock.unlock() }
        return stderrTail
    }

    public var pendingRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingRequests.count
    }

    public init() {}

    deinit {
        if let proc = runningProcess() {
            ProcessTreeTerminator.terminate(process: proc, force: true, gracefulTimeout: 0.2, killTimeout: 0.5)
        }
        failAllPending(with: WorkerTransportError.alreadyStopped)
    }

    public func start(executableURL: URL, arguments: [String], cwd: String) throws {
        var isDir: ObjCBool = false
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw WorkerTransportError.invalidDirectory(cwd)
        }

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ShellRunner.loginShellEnvironment()
        env["NO_COLOR"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        stdoutReadLock.lock()
        stdoutDrained = false
        stdoutReadLock.unlock()

        lock.lock()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        self._stopped = false
        lock.unlock()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            self.stdoutReadLock.lock()
            if self.stdoutDrained {
                handle.readabilityHandler = nil
                self.stdoutReadLock.unlock()
                return
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self.stdoutDrained = true
                self.stdoutReadLock.unlock()
                self.flushStdoutRemainder()
                return
            }
            let lines = self.appendAndExtractStdoutLines(chunk)
            self.stdoutReadLock.unlock()
            for line in lines {
                self.handleIncomingLine(line)
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeStderrChunk(chunk)
        }

        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            let code = finished.terminationStatus
            self.lock.lock()
            let outPipe = self.stdoutPipe
            let errPipe = self.stderrPipe
            self.stdoutPipe = nil
            self.stderrPipe = nil
            let exitCallback = self.onExit
            self.lock.unlock()

            // Synchronously drain any unread bytes still buffered in the OS pipe before closing.
            self.drainStdoutPipe(outPipe)
            self.flushStdoutRemainder()

            errPipe?.fileHandleForReading.readabilityHandler = nil
            try? outPipe?.fileHandleForReading.close()
            try? errPipe?.fileHandleForReading.close()

            self.lock.lock()
            self._stopped = true
            self.lock.unlock()

            self.failAllPending(with: WorkerTransportError.alreadyStopped)
            exitCallback?(code)
        }

        do {
            try proc.run()
        } catch {
            lock.lock()
            self._stopped = true
            self.process = nil
            self.stdinPipe = nil
            self.stdoutPipe = nil
            self.stderrPipe = nil
            lock.unlock()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            throw WorkerTransportError.protocolError("無法啟動 JSON-RPC 子行程：\(error.localizedDescription)")
        }

        lock.lock()
        self._pid = proc.processIdentifier
        lock.unlock()
    }

    public func sendRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval = 30.0
    ) async throws -> JSONValueBox {
        let (reqId, key): (Int, String) = try lock.withLock {
            guard !_stopped, process?.isRunning == true else {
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
                    try writeJSONLine(envelope)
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
        try writeJSONLine(envelope)
    }

    public func sendResultResponse(id: JSONValueBox, result: [String: Any]) throws {
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id.rawValue,
            "result": result
        ]
        try writeJSONLine(envelope)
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
        try writeJSONLine(envelope)
    }

    public func stop(force: Bool) async {
        let (proc, inPipe, outPipe, errPipe): (Process?, Pipe?, Pipe?, Pipe?) = lock.withLock {
            let p = process
            let i = stdinPipe
            let o = stdoutPipe
            let e = stderrPipe
            _stopped = true
            stdinPipe = nil
            stdoutPipe = nil
            stderrPipe = nil
            return (p, i, o, e)
        }

        stdoutReadLock.withLock {
            stdoutDrained = true
            outPipe?.fileHandleForReading.readabilityHandler = nil
        }
        errPipe?.fileHandleForReading.readabilityHandler = nil
        failAllPending(with: WorkerTransportError.alreadyStopped)

        writeLock.withLock {
            try? inPipe?.fileHandleForWriting.close()
        }

        if let proc {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    ProcessTreeTerminator.terminate(process: proc, force: force)
                    done.resume()
                }
            }
        }

        try? outPipe?.fileHandleForReading.close()
        try? errPipe?.fileHandleForReading.close()
    }

    // MARK: - Internal NDJSON I/O

    private func writeJSONLine(_ object: [String: Any]) throws {
        lock.lock()
        let stopped = _stopped
        let inPipe = stdinPipe
        let proc = process
        lock.unlock()

        guard !stopped, let inPipe, let proc, proc.isRunning else {
            throw WorkerTransportError.alreadyStopped
        }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)

        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            try inPipe.fileHandleForWriting.write(contentsOf: data)
        } catch {
            throw WorkerTransportError.protocolError("寫入 JSON-RPC stdin 失敗：\(error.localizedDescription)")
        }
    }

    private func drainStdoutPipe(_ outPipe: Pipe?) {
        guard let readHandle = outPipe?.fileHandleForReading else { return }
        var drainedLines: [String] = []
        stdoutReadLock.lock()
        readHandle.readabilityHandler = nil
        if !stdoutDrained {
            stdoutDrained = true
            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                drainedLines.append(contentsOf: appendAndExtractStdoutLines(chunk))
            }
        }
        stdoutReadLock.unlock()
        for line in drainedLines {
            handleIncomingLine(line)
        }
    }

    private func appendAndExtractStdoutLines(_ chunk: Data) -> [String] {
        lock.lock()
        stdoutBuffer.append(chunk)
        var lines: [String] = []
        while let newlineIdx = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<newlineIdx)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newlineIdx)
            let trimmed = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lines.append(trimmed) }
        }
        if stdoutBuffer.count > Self.maxStdoutBufferBytes {
            stdoutBuffer.removeAll(keepingCapacity: false)
        }
        lock.unlock()
        return lines
    }

    private func flushStdoutRemainder() {
        lock.lock()
        let remainder = stdoutBuffer
        stdoutBuffer.removeAll()
        lock.unlock()
        guard !remainder.isEmpty else { return }
        let trimmed = String(decoding: remainder, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { handleIncomingLine(trimmed) }
    }

    private func consumeStderrChunk(_ chunk: Data) {
        let text = String(decoding: chunk, as: UTF8.self)
        lock.lock()
        stderrTail.append(text)
        if stderrTail.count > 4096 { stderrTail = String(stderrTail.suffix(4096)) }
        lock.unlock()
    }

    private func handleIncomingLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        let hasMethod = (json["method"] as? String) != nil
        let rawId = json["id"]
        let hasId = rawId != nil && !(rawId is NSNull)

        if hasMethod && !hasId {
            // Server -> Client notification
            let method = (json["method"] as? String) ?? ""
            let params = JSONValueBox(json["params"] ?? ([String: Any]()))
            lock.lock()
            let handler = onNotification
            lock.unlock()
            handler?(method, params)
            return
        }

        if hasMethod && hasId, let rawId {
            // Server -> Client request (e.g. approval / permission request)
            let method = (json["method"] as? String) ?? ""
            let params = JSONValueBox(json["params"] ?? ([String: Any]()))
            lock.lock()
            let handler = onServerRequest
            lock.unlock()
            handler?(JSONValueBox(rawId), method, params)
            return
        }

        if hasId, let rawId {
            // Response to a Client -> Server request
            let key = JSONValueBox(rawId).idKey
            lock.lock()
            let cont = pendingRequests.removeValue(forKey: key)
            lock.unlock()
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
        lock.lock()
        let pending = Array(pendingRequests.values)
        pendingRequests.removeAll()
        lock.unlock()
        for cont in pending {
            cont.resume(throwing: error)
        }
    }

    private func runningProcess() -> Process? {
        lock.lock()
        defer { lock.unlock() }
        return (process?.isRunning == true) ? process : nil
    }
}
