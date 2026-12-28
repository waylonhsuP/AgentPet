import Foundation
import Darwin
import CMacPTY

/// Manages an interactive AI CLI child process hosted directly inside a macOS POSIX PTY,
/// removing any dependency on external `tmux` while guaranteeing clean process-group shutdown.
public final class ManagedPTYSession: @unchecked Sendable {
    public let sessionId: String
    public let pid: Int32
    public let providerId: String
    public let directoryPath: String

    private let lock = NSLock()
    private var masterFD: Int32
    private var readSource: DispatchSourceRead?
    private let screen: VirtualTerminalScreen
    private var hasExited: Bool = false
    private let onExit: ((Int32) -> Void)?

    private static let readerQueue = DispatchQueue(label: "agentpet.pty.reader", qos: .utility, attributes: .concurrent)

    init(
        sessionId: String,
        pid: Int32,
        providerId: String,
        directoryPath: String,
        masterFD: Int32,
        cols: Int,
        rows: Int,
        onExit: ((Int32) -> Void)?
    ) {
        self.sessionId = sessionId
        self.pid = pid
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.masterFD = masterFD
        self.screen = VirtualTerminalScreen(cols: cols, rows: rows)
        self.onExit = onExit

        _ = ap_pty_set_nonblocking(masterFD)
        startReading()
    }

    deinit {
        closeMasterLocked()
    }

    public var isAlive: Bool {
        lock.lock()
        let exited = hasExited
        let fd = masterFD
        lock.unlock()
        if exited || fd < 0 { return false }

        var childExited: Int32 = 0
        var status: Int32 = 0
        _ = ap_pty_waitpid_nohang(pid, &childExited, &status)
        if childExited != 0 {
            markExitedAndClose()
            return false
        }
        return Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    public func captureVisibleScreen() -> String {
        lock.lock()
        let text = screen.visibleText()
        lock.unlock()
        return text
    }

    public func writeLiteralText(_ text: String) -> String? {
        writeRawBytes(Array(text.utf8))
    }

    public func pasteText(_ text: String) -> String? {
        lock.lock()
        let useBracketed = screen.bracketedPasteEnabled
        lock.unlock()

        if useBracketed {
            var bytes: [UInt8] = Array("\u{1B}[200~".utf8)
            bytes.append(contentsOf: text.utf8)
            bytes.append(contentsOf: "\u{1B}[201~".utf8)
            return writeRawBytes(bytes)
        }
        return writeRawBytes(Array(text.utf8))
    }

    public func sendNamedKey(_ keyName: String) -> String? {
        let bytes: [UInt8]
        switch keyName {
        case "C-m", "Enter": bytes = [0x0D]
        case "Escape": bytes = [0x1B]
        case "Space": bytes = [0x20]
        case "Up": bytes = Array("\u{1B}[A".utf8)
        case "Down": bytes = Array("\u{1B}[B".utf8)
        case "Right": bytes = Array("\u{1B}[C".utf8)
        case "Left": bytes = Array("\u{1B}[D".utf8)
        case "Tab": bytes = [0x09]
        case "C-c": bytes = [0x03]
        default: bytes = Array(keyName.utf8)
        }
        return writeRawBytes(bytes)
    }

    /// Terminates the entire child process group (`-pid`) and closes the PTY master descriptor.
    public func terminate(force: Bool = false) {
        let sig: Int32 = force ? SIGKILL : SIGTERM
        if pid > 1 {
            _ = Darwin.kill(-pid, sig)
            _ = Darwin.kill(pid, sig)
        }
        markExitedAndClose()

        if !force && pid > 1 {
            let targetPid = pid
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.2) {
                var childExited: Int32 = 0
                var status: Int32 = 0
                _ = ap_pty_waitpid_nohang(targetPid, &childExited, &status)
                if childExited == 0 && (Darwin.kill(targetPid, 0) == 0 || errno == EPERM) {
                    _ = Darwin.kill(-targetPid, SIGKILL)
                    _ = Darwin.kill(targetPid, SIGKILL)
                    _ = ap_pty_waitpid_nohang(targetPid, &childExited, &status)
                }
            }
        } else if pid > 1 {
            var childExited: Int32 = 0
            var status: Int32 = 0
            _ = ap_pty_waitpid_nohang(pid, &childExited, &status)
        }
    }

    /// Synchronous hard cleanup used during app termination so zero background processes remain.
    func terminateSyncForShutdown() {
        if pid > 1 {
            _ = Darwin.kill(-pid, SIGTERM)
            _ = Darwin.kill(pid, SIGTERM)
        }
        markExitedAndClose()
    }

    func forceKillIfAliveSync() {
        guard pid > 1 else { return }
        var childExited: Int32 = 0
        var status: Int32 = 0
        _ = ap_pty_waitpid_nohang(pid, &childExited, &status)
        if childExited == 0 && (Darwin.kill(pid, 0) == 0 || errno == EPERM) {
            _ = Darwin.kill(-pid, SIGKILL)
            _ = Darwin.kill(pid, SIGKILL)
            _ = ap_pty_waitpid_nohang(pid, &childExited, &status)
        }
    }

    // MARK: - Private I/O

    private func startReading() {
        let fd = masterFD
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.readerQueue)
        source.setEventHandler { [weak self] in
            self?.drainAvailableOutput()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        lock.lock()
        self.readSource = source
        lock.unlock()
        source.resume()
    }

    private func drainAvailableOutput() {
        lock.lock()
        let fd = masterFD
        lock.unlock()
        guard fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                lock.lock()
                let responses = screen.feed(chunk)
                lock.unlock()
                for reply in responses {
                    _ = writeRawBytes(Array(reply))
                }
            } else if n == 0 {
                markExitedAndClose()
                break
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                if err == EINTR { continue }
                markExitedAndClose()
                break
            }
        }
    }

    private func writeRawBytes(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty else { return nil }
        lock.lock()
        let fd = masterFD
        let exited = hasExited
        lock.unlock()
        guard !exited && fd >= 0 else { return "目標內建終端進程已結束" }

        var written = 0
        let deadline = Date().addingTimeInterval(2.0)
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            while written < bytes.count {
                let res = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                if res > 0 {
                    written += res
                } else if res < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        if Date() >= deadline { return "寫入內建終端逾時" }
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = Darwin.poll(&pfd, 1, 50)
                        continue
                    }
                    return "寫入內建終端失敗（errno \(err)）"
                } else {
                    return "目標內建終端進程已關閉"
                }
            }
            return nil
        }
    }

    private func markExitedAndClose() {
        lock.lock()
        let alreadyExited = hasExited
        hasExited = true
        let source = readSource
        readSource = nil
        let fd = masterFD
        masterFD = -1
        lock.unlock()

        if let source {
            source.cancel() // Cancel handler closes `fd`.
        } else if fd >= 0 {
            Darwin.close(fd)
        }

        var childExited: Int32 = 0
        var status: Int32 = 0
        _ = ap_pty_waitpid_nohang(pid, &childExited, &status)

        if !alreadyExited {
            onExit?(pid)
        }
    }

    private func closeMasterLocked() {
        if let source = readSource {
            readSource = nil
            masterFD = -1
            source.cancel()
        } else if masterFD >= 0 {
            let fd = masterFD
            masterFD = -1
            Darwin.close(fd)
        }
    }
}

/// Process-wide registry of all AI CLI sessions spawned and owned directly by AgentPet's built-in PTY.
public final class ManagedPTYManager: @unchecked Sendable {
    public static let shared = ManagedPTYManager()

    private let lock = NSLock()
    private var sessionsByPid: [Int32: ManagedPTYSession] = [:]

    private init() {}

    public func spawn(
        providerId: String,
        executableURL: URL,
        arguments: [String],
        directoryPath: String,
        environment: [String: String]? = nil,
        cols: Int = 140,
        rows: Int = 40
    ) -> (session: ManagedPTYSession?, errorMessage: String?) {
        var env = environment ?? ShellRunner.enrichedEnvironment()
        if env["TERM"] == nil || env["TERM"] == "dumb" { env["TERM"] = "xterm-256color" }
        if env["COLORTERM"] == nil { env["COLORTERM"] = "truecolor" }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        if env["LC_ALL"] == nil { env["LC_ALL"] = "en_US.UTF-8" }

        let argvStrings = [executableURL.path] + arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        var masterFD: Int32 = -1
        var childPid: pid_t = -1
        let spawnErr: Int32 = withCStringArray(argvStrings) { cArgv in
            withCStringArray(envStrings) { cEnvp in
                ap_pty_spawn(
                    executableURL.path,
                    cArgv,
                    cEnvp,
                    directoryPath,
                    Int32(cols),
                    Int32(rows),
                    &masterFD,
                    &childPid
                )
            }
        }

        guard spawnErr == 0, masterFD >= 0, childPid > 1 else {
            let msg = String(cString: strerror(spawnErr))
            return (nil, "內建終端啟動失敗：\(msg)")
        }

        let sessionId = "ap-pty-\(childPid)"
        let session = ManagedPTYSession(
            sessionId: sessionId,
            pid: childPid,
            providerId: providerId,
            directoryPath: directoryPath,
            masterFD: masterFD,
            cols: cols,
            rows: rows,
            onExit: { [weak self] exitedPid in
                self?.removeSession(pid: exitedPid)
            }
        )

        lock.lock()
        sessionsByPid[childPid] = session
        lock.unlock()

        return (session, nil)
    }

    public func session(for pid: Int32) -> ManagedPTYSession? {
        lock.lock()
        let direct = sessionsByPid[pid]
        lock.unlock()
        return direct
    }

    /// Resolves a managed PTY session for either the spawned PID itself or any descendant process (e.g. a node child).
    public func sessionMatching(pid: Int32, processTable: [Int32: ProcessTreeNode]) -> ManagedPTYSession? {
        if let direct = session(for: pid) { return direct }
        let ancestors = ProcessTreeResolver.ancestors(of: pid, in: processTable)
        lock.lock()
        defer { lock.unlock() }
        for node in ancestors {
            if let matched = sessionsByPid[node.pid] {
                return matched
            }
        }
        return nil
    }

    public func captureVisibleScreen(for pid: Int32) -> String? {
        session(for: pid)?.captureVisibleScreen()
    }

    public func isManaged(pid: Int32) -> Bool {
        session(for: pid) != nil
    }

    @discardableResult
    public func terminate(pid: Int32, force: Bool = false) -> Bool {
        lock.lock()
        let direct = sessionsByPid.removeValue(forKey: pid)
        lock.unlock()

        if let direct {
            direct.terminate(force: force)
            return true
        }

        // Also check if `pid` is a descendant of one of our managed PTY leaders.
        let table = ProcessTreeResolver.captureTable()
        let ancestors = ProcessTreeResolver.ancestors(of: pid, in: table)
        lock.lock()
        var matched: ManagedPTYSession?
        for node in ancestors {
            if let s = sessionsByPid.removeValue(forKey: node.pid) {
                matched = s
                break
            }
        }
        lock.unlock()

        if let matched {
            matched.terminate(force: force)
            return true
        }
        return false
    }

    /// Terminates every AgentPet-managed PTY session cleanly during app shutdown so zero orphan processes survive.
    public func terminateAll() {
        lock.lock()
        let all = Array(sessionsByPid.values)
        sessionsByPid.removeAll()
        lock.unlock()

        guard !all.isEmpty else { return }
        for session in all {
            session.terminateSyncForShutdown()
        }
        Thread.sleep(forTimeInterval: 0.18)
        for session in all {
            session.forceKillIfAliveSync()
        }
    }

    private func removeSession(pid: Int32) {
        lock.lock()
        sessionsByPid.removeValue(forKey: pid)
        lock.unlock()
    }

    private func withCStringArray<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var cStrings: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil { free(ptr) }
        }
        return cStrings.withUnsafeBufferPointer { buf in
            body(buf.baseAddress!)
        }
    }
}
