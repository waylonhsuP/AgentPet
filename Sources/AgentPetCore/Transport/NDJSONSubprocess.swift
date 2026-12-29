import Foundation
import Darwin

/// Shared internal NDJSON subprocess wrapper used by `StdioJSONRPCClient` and
/// `ClaudeStreamJSONTransport`. Encapsulates `Process` launch, `Pipe` setup with
/// `F_SETNOSIGPIPE`, synchronized `stdoutReadLock` / EOF pipe draining, 4 MB NDJSON
/// buffer capping, `stderr` ring tail, and guaranteed `ProcessTreeTerminator` teardown.
internal final class NDJSONSubprocess: @unchecked Sendable {
    static let maxStdoutBufferBytes = 4 * 1024 * 1024

    private let lock = NSLock()
    private let writeLock = NSLock()
    private let stdoutReadLock = NSLock()

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var _pid: Int32?
    private var _started = false
    private var _stopped = false
    private var stdoutDrained = false
    private var stdoutBuffer = Data()
    private var stderrTail = ""

    private var onLine: (@Sendable (_ line: String) -> Void)?
    private var onExit: (@Sendable (_ exitCode: Int32) -> Void)?

    var pid: Int32? {
        lock.withLock { _pid }
    }

    var isRunning: Bool {
        lock.withLock { _started && !_stopped && (process?.isRunning == true) }
    }

    var recentStderr: String {
        lock.withLock { stderrTail }
    }

    init() {}

    deinit {
        if let proc = runningProcess() {
            ProcessTreeTerminator.terminate(process: proc, force: true, gracefulTimeout: 0.2, killTimeout: 0.5)
        }
    }

    func start(
        executableURL: URL,
        arguments: [String],
        cwd: String,
        label: String = "subprocess",
        onLine: (@Sendable (_ line: String) -> Void)? = nil,
        onExit: (@Sendable (_ exitCode: Int32) -> Void)? = nil
    ) throws {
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

        stdoutReadLock.withLock {
            stdoutDrained = false
        }

        let alreadyStarted: Bool = lock.withLock {
            if _started { return true }
            _started = true
            _stopped = false
            self.process = proc
            self.stdinPipe = inPipe
            self.stdoutPipe = outPipe
            self.stderrPipe = errPipe
            self.onLine = onLine
            self.onExit = onExit
            return false
        }
        if alreadyStarted { return }

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let result: (lines: [String], hitEOF: Bool) = self.stdoutReadLock.withLock {
                if self.stdoutDrained {
                    handle.readabilityHandler = nil
                    return ([], false)
                }
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    self.stdoutDrained = true
                    return ([], true)
                }
                return (self.appendAndExtractStdoutLines(chunk), false)
            }
            if result.hitEOF {
                self.flushStdoutRemainder()
                return
            }
            if !result.lines.isEmpty {
                let handler = self.lock.withLock { self.onLine }
                for line in result.lines {
                    handler?(line)
                }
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
            let (outP, errP, exitCallback): (Pipe?, Pipe?, (@Sendable (Int32) -> Void)?) = self.lock.withLock {
                let o = self.stdoutPipe
                let e = self.stderrPipe
                let cb = self.onExit
                self.stdoutPipe = nil
                self.stderrPipe = nil
                self.onExit = nil
                return (o, e, cb)
            }

            // Synchronously drain any unread bytes still buffered in the OS pipe before closing.
            self.drainStdoutPipe(outP)
            self.flushStdoutRemainder()

            errP?.fileHandleForReading.readabilityHandler = nil
            try? outP?.fileHandleForReading.close()
            try? errP?.fileHandleForReading.close()

            self.lock.withLock {
                self._stopped = true
                self.onLine = nil
            }
            exitCallback?(code)
        }

        do {
            try proc.run()
        } catch {
            lock.withLock {
                _started = false
                _stopped = true
                self.process = nil
                self.stdinPipe = nil
                self.stdoutPipe = nil
                self.stderrPipe = nil
                self.onLine = nil
                self.onExit = nil
            }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            throw WorkerTransportError.protocolError("無法啟動 \(label)：\(error.localizedDescription)")
        }

        lock.withLock {
            _pid = proc.processIdentifier
        }
    }

    func writeJSONLine(_ object: [String: Any], errorLabel: String = "stdin") throws {
        let (stopped, inPipe, proc): (Bool, Pipe?, Process?) = lock.withLock {
            (_stopped, stdinPipe, process)
        }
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
            throw WorkerTransportError.protocolError("寫入 \(errorLabel) 失敗：\(error.localizedDescription)")
        }
    }

    func stop(force: Bool) async {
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

        // Close stdin first to signal clean EOF before sending signals.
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

    // MARK: - Internal Pipe Draining & Buffering

    private func drainStdoutPipe(_ outPipe: Pipe?) {
        guard let readHandle = outPipe?.fileHandleForReading else { return }
        let drainedLines: [String] = stdoutReadLock.withLock {
            readHandle.readabilityHandler = nil
            guard !stdoutDrained else { return [] }
            stdoutDrained = true
            var lines: [String] = []
            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                lines.append(contentsOf: appendAndExtractStdoutLines(chunk))
            }
            return lines
        }
        guard !drainedLines.isEmpty else { return }
        let handler = lock.withLock { onLine }
        for line in drainedLines {
            handler?(line)
        }
    }

    private func appendAndExtractStdoutLines(_ chunk: Data) -> [String] {
        lock.withLock {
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
            return lines
        }
    }

    private func flushStdoutRemainder() {
        let remainder: Data = lock.withLock {
            let copy = stdoutBuffer
            stdoutBuffer.removeAll()
            return copy
        }
        guard !remainder.isEmpty else { return }
        let trimmed = String(decoding: remainder, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let handler = lock.withLock { onLine }
        handler?(trimmed)
    }

    private func consumeStderrChunk(_ chunk: Data) {
        let text = String(decoding: chunk, as: UTF8.self)
        lock.withLock {
            stderrTail.append(text)
            if stderrTail.count > 4096 {
                stderrTail = String(stderrTail.suffix(4096))
            }
        }
    }

    private func runningProcess() -> Process? {
        lock.withLock {
            (process?.isRunning == true) ? process : nil
        }
    }
}
