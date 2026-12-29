import Foundation
import Darwin

/// Structured HTTP response returned by local control-plane handlers.
public struct LocalHTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let statusText: String
    public let body: Data

    public init(statusCode: Int, statusText: String, body: Data) {
        self.statusCode = statusCode
        self.statusText = statusText
        self.body = body
    }

    public static func json(_ statusCode: Int, _ statusText: String, _ jsonString: String) -> LocalHTTPResponse {
        LocalHTTPResponse(statusCode: statusCode, statusText: statusText, body: Data(jsonString.utf8))
    }

    public static func encodable<T: Encodable>(_ statusCode: Int, _ statusText: String, _ value: T) -> LocalHTTPResponse {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(value) {
            return LocalHTTPResponse(statusCode: statusCode, statusText: statusText, body: data)
        }
        return .error(500, "Internal Server Error", code: "encoding_failed", message: "Failed to encode JSON response")
    }

    public static func error(
        _ statusCode: Int,
        _ statusText: String,
        code: String,
        message: String? = nil
    ) -> LocalHTTPResponse {
        struct ErrorPayload: Encodable {
            let ok: Bool
            let error: String
            let message: String?
        }
        return .encodable(statusCode, statusText, ErrorPayload(ok: false, error: code, message: message))
    }
}

/// Lightweight local IPC server for CLI hook notifications and the multi-agent control plane.
/// Listens on both a Unix domain socket (`/tmp/agentpet.sock`) and localhost-only HTTP (`127.0.0.1:17890`).
public final class LocalHookServer: @unchecked Sendable {
    public let socketPath: String
    public let httpPort: UInt16
    public let controlTokenPath: String?

    private let bindEphemeralHTTPPort: Bool
    private let controlService: AgentControlService?
    private let hookSessionRegistry: HookSessionRegistry
    private let onEvent: @Sendable (HookEvent) -> Void
    private let queue = DispatchQueue(label: "com.agentpet.hookserver", qos: .utility, attributes: .concurrent)

    private let stateLock = NSLock()
    private var unixSource: DispatchSourceRead?
    private var httpSource: DispatchSourceRead?
    private var _boundHTTPPort: UInt16 = 0
    private var _activeControlToken: String?
    private var _wroteTokenFile: Bool = false
    private var _isStopped: Bool = false

    public var boundHTTPPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _boundHTTPPort
    }

    public var activeControlToken: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeControlToken
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isStopped
    }

    public init(
        socketPath: String = ProcessInfo.processInfo.environment["AGENTPET_SOCKET_PATH"] ?? "/tmp/agentpet.sock",
        httpPort: UInt16 = UInt16(ProcessInfo.processInfo.environment["AGENTPET_HTTP_PORT"] ?? "") ?? 17890,
        controlService: AgentControlService? = nil,
        hookSessionRegistry: HookSessionRegistry = .shared,
        controlTokenPath: String? = ControlTokenStore.defaultTokenPath,
        controlToken: String? = nil,
        bindEphemeralHTTPPort: Bool = false,
        onEvent: @escaping @Sendable (HookEvent) -> Void
    ) {
        self.socketPath = socketPath
        self.httpPort = httpPort
        self.controlService = controlService
        self.hookSessionRegistry = hookSessionRegistry
        self.controlTokenPath = controlTokenPath
        self.bindEphemeralHTTPPort = bindEphemeralHTTPPort
        self.onEvent = onEvent
        if let controlToken, !controlToken.isEmpty {
            self._activeControlToken = controlToken
        } else if controlService != nil {
            self._activeControlToken = ControlTokenStore.generateToken(byteCount: 32)
        }
    }

    deinit { stop() }

    public func start() {
        stateLock.lock()
        _isStopped = false
        let token = _activeControlToken
        let shouldWriteToken = (controlService != nil) && (token != nil) && (controlTokenPath != nil)
        stateLock.unlock()

        if shouldWriteToken, let token, let tokenPath = controlTokenPath {
            do {
                try ControlTokenStore.writeToken(token, to: tokenPath)
                stateLock.lock()
                _wroteTokenFile = true
                stateLock.unlock()
            } catch {
                fputs("[AgentPet] Warning: failed to write control token to \(tokenPath): \(error)\n", stderr)
            }
        }

        let unix = socketPath.isEmpty ? nil : startUnixListener()
        let http = (httpPort > 0 || bindEphemeralHTTPPort) ? startHTTPListener() : nil

        stateLock.lock()
        unixSource = unix
        httpSource = http
        stateLock.unlock()
    }

    public func stop() {
        stateLock.lock()
        _isStopped = true
        let unix = unixSource
        unixSource = nil
        let http = httpSource
        httpSource = nil
        let wroteToken = _wroteTokenFile
        _wroteTokenFile = false
        let token = _activeControlToken
        stateLock.unlock()

        unix?.cancel()
        http?.cancel()
        if !socketPath.isEmpty {
            Darwin.unlink(socketPath)
        }
        if wroteToken, let tokenPath = controlTokenPath {
            ControlTokenStore.removeToken(at: tokenPath, matching: token)
        }
    }

    private enum Mode { case unix, http }

    private func makeAcceptSource(fd: Int32, mode: Mode) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while Darwin.poll(&pfd, 1, 0) > 0 {
                let clientFD = Darwin.accept(fd, nil, nil)
                guard clientFD >= 0 else { break }
                self?.queue.async { [weak self] in self?.handleClient(fd: clientFD, mode: mode) }
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        return source
    }

    private func startUnixListener() -> DispatchSourceRead? {
        Darwin.unlink(socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { Darwin.close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in pathBytes.withUnsafeBytes { dst.copyMemory(from: $0) } }

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else { Darwin.close(fd); return nil }
        return makeAcceptSource(fd: fd, mode: .unix)
    }

    private func startHTTPListener() -> DispatchSourceRead? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = (bindEphemeralHTTPPort ? UInt16(0) : httpPort).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 32) == 0 else { Darwin.close(fd); return nil }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &actualAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &actualLen)
            }
        }
        if gotName == 0 {
            let resolvedPort = UInt16(bigEndian: actualAddr.sin_port)
            stateLock.lock()
            _boundHTTPPort = resolvedPort
            stateLock.unlock()
        }

        return makeAcceptSource(fd: fd, mode: .http)
    }

    private func handleClient(fd: Int32, mode: Mode) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        guard let data = readRequestData(from: fd, mode: mode), !data.isEmpty else { return }

        switch mode {
        case .unix:
            guard let text = String(data: data, encoding: .utf8) else { return }
            let accepted = text.split(whereSeparator: \.isNewline).reduce(0) { count, line in
                guard let lineData = String(line).data(using: .utf8), let event = Self.decodeHookEvent(from: lineData) else { return count }
                onEvent(event); return count + 1
            }
            writeAll(accepted > 0 ? "{\"ok\":true,\"accepted\":\(accepted)}\n" : "{\"ok\":false}\n", to: fd)

        case .http:
            guard let raw = String(data: data, encoding: .utf8), let req = Self.parseHTTPRequest(raw) else {
                writeHTTPResponse(.error(400, "Bad Request", code: "invalid_http"), to: fd)
                return
            }
            if req.method == "GET" && req.path == "/health" {
                let port = boundHTTPPort > 0 ? boundHTTPPort : httpPort
                writeHTTP("200 OK", "{\"ok\":true,\"socket\":\"\(socketPath)\",\"httpPort\":\(port)}", to: fd)
            } else if req.method == "POST" && req.path == "/event" {
                if let event = Self.decodeHookEvent(from: req.body) {
                    onEvent(event)
                    writeHTTP("200 OK", "{\"ok\":true}", to: fd)
                } else {
                    writeHTTPResponse(.error(400, "Bad Request", code: "invalid_json"), to: fd)
                }
            } else if req.method == "POST" && req.path == "/hooks/claude" {
                let headerPid = req.headers["x-agentpet-caller-pid"].flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                let result = hookSessionRegistry.ingestClaudeHook(data: req.body, callerPid: headerPid)
                if let event = result.event {
                    onEvent(event)
                }
                if result.binding != nil || result.event != nil {
                    // Return empty JSON object per Claude Code HTTP hook contract so we observe without blocking.
                    writeHTTP("200 OK", "{}", to: fd)
                } else {
                    writeHTTPResponse(.error(400, "Bad Request", code: "invalid_hook_payload"), to: fd)
                }
            } else if req.method == "POST" && req.path == "/hooks/agy" {
                let headerPid = req.headers["x-agentpet-caller-pid"].flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                let result = hookSessionRegistry.ingestAgyHook(data: req.body, callerPid: headerPid)
                if let event = result.event {
                    onEvent(event)
                }
                if result.binding != nil || result.event != nil {
                    writeHTTP("200 OK", "{}", to: fd)
                } else {
                    writeHTTPResponse(.error(400, "Bad Request", code: "invalid_hook_payload"), to: fd)
                }
            } else if req.path == "/agents" || req.path.hasPrefix("/agents/") {
                guard let expectedToken = activeControlToken,
                      let providedToken = req.bearerToken,
                      Self.constantTimeEquals(providedToken, expectedToken) else {
                    writeHTTPResponse(
                        .error(401, "Unauthorized", code: "unauthorized", message: "Missing or invalid Bearer token"),
                        to: fd
                    )
                    return
                }
                guard let controlService else {
                    writeHTTPResponse(
                        .error(503, "Service Unavailable", code: "control_disabled", message: "Agent control service is not attached"),
                        to: fd
                    )
                    return
                }
                let response = controlService.handle(request: req) { [weak self] in
                    self?.isStopped ?? true
                }
                writeHTTPResponse(response, to: fd)
            } else {
                writeHTTPResponse(.error(404, "Not Found", code: "not_found"), to: fd)
            }
        }
    }

    private func readRequestData(from fd: Int32, mode: Mode) -> Data? {
        let maxHeaderBytes = 65_536
        let maxTotalBytes = 1_048_576
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var data = Data()

        func readChunk() -> Int {
            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                return n
            }
        }

        let first = readChunk()
        guard first > 0 else { return nil }
        data.append(contentsOf: buffer[0..<first])

        guard mode == .http else { return data }

        let crlfSep = Data("\r\n\r\n".utf8)
        let lfSep = Data("\n\n".utf8)

        var headerEndRange = data.range(of: crlfSep) ?? data.range(of: lfSep)
        while headerEndRange == nil && data.count < maxHeaderBytes {
            let more = readChunk()
            if more <= 0 { break }
            data.append(contentsOf: buffer[0..<more])
            headerEndRange = data.range(of: crlfSep) ?? data.range(of: lfSep)
        }

        guard let headerRange = headerEndRange,
              let headerStr = String(data: data[..<headerRange.lowerBound], encoding: .utf8),
              let expected = Self.expectedHTTPBodyLength(from: headerStr),
              expected > 0 else {
            return data
        }

        let bodyStart = headerRange.upperBound
        let targetTotal = min(bodyStart + expected, maxTotalBytes)
        while data.count < targetTotal {
            let more = readChunk()
            if more <= 0 { break }
            data.append(contentsOf: buffer[0..<more])
        }
        return data
    }

    private func writeHTTP(_ status: String, _ body: String, to fd: Int32) {
        let bodyData = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var responseData = Data(header.utf8)
        responseData.append(bodyData)
        writeAll(responseData, to: fd)
    }

    private func writeHTTPResponse(_ response: LocalHTTPResponse, to fd: Int32) {
        let header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\nContent-Type: application/json\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        var responseData = Data(header.utf8)
        responseData.append(response.body)
        writeAll(responseData, to: fd)
    }

    private func writeAll(_ string: String, to fd: Int32) {
        writeAll(Data(string.utf8), to: fd)
    }

    /// Writes the entire buffer to `fd` in a loop, handling partial writes, `EINTR`, and `EAGAIN`/`EWOULDBLOCK`.
    private func writeAll(_ data: Data, to fd: Int32) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            let total = rawBuf.count
            let deadline = Date().addingTimeInterval(10.0)
            while written < total {
                let res = Darwin.write(fd, base.advanced(by: written), total - written)
                if res > 0 {
                    written += res
                } else if res < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        if Date() >= deadline { break }
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = Darwin.poll(&pfd, 1, 50)
                        continue
                    }
                    break
                } else {
                    break
                }
            }
        }
    }

    public struct ParsedHTTPRequest: Equatable, Sendable {
        public let method: String
        public let path: String
        public let queryItems: [String: String]
        public let headers: [String: String]
        public let body: Data

        public init(
            method: String,
            path: String,
            queryItems: [String: String] = [:],
            headers: [String: String] = [:],
            body: Data
        ) {
            self.method = method
            self.path = path
            self.queryItems = queryItems
            self.headers = headers
            self.body = body
        }

        public var authorizationHeader: String? {
            headers["authorization"]
        }

        public var bearerToken: String? {
            guard let auth = authorizationHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
                  auth.count > 7,
                  auth.prefix(7).lowercased() == "bearer " else {
                return nil
            }
            let token = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            return token.isEmpty ? nil : token
        }
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(aBytes, bBytes) {
            diff |= (x ^ y)
        }
        return diff == 0
    }

    public static func decodeHookEvent(from data: Data) -> HookEvent? {
        try? JSONDecoder().decode(HookEvent.self, from: data)
    }

    public static func parseHTTPRequest(_ raw: String) -> ParsedHTTPRequest? {
        let sep = raw.contains("\r\n\r\n") ? "\r\n\r\n" : "\n\n"
        let headerPart = raw.range(of: sep).map { raw[..<$0.lowerBound] } ?? raw[...]
        let bodyString = raw.range(of: sep).map { String(raw[$0.upperBound...]) } ?? ""
        let headerLines = headerPart.split(whereSeparator: \.isNewline).map(String.init)
        guard let firstLine = headerLines.first else { return nil }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let (cleanPath, queryItems) = parsePathAndQuery(rawTarget)

        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() {
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let name = line[..<colonIdx].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                headers[name] = value
            }
        }

        return ParsedHTTPRequest(
            method: method,
            path: cleanPath,
            queryItems: queryItems,
            headers: headers,
            body: Data(bodyString.utf8)
        )
    }

    private static func parsePathAndQuery(_ rawTarget: String) -> (String, [String: String]) {
        guard let qIdx = rawTarget.firstIndex(of: "?") else {
            return (rawTarget, [:])
        }
        let path = String(rawTarget[..<qIdx])
        let queryString = String(rawTarget[rawTarget.index(after: qIdx)...])
        var items: [String: String] = [:]
        for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
            if let eqIdx = pair.firstIndex(of: "=") {
                let rawKey = String(pair[..<eqIdx]).replacingOccurrences(of: "+", with: " ")
                let rawVal = String(pair[pair.index(after: eqIdx)...]).replacingOccurrences(of: "+", with: " ")
                let key = rawKey.removingPercentEncoding ?? rawKey
                let val = rawVal.removingPercentEncoding ?? rawVal
                if !key.isEmpty { items[key] = val }
            } else {
                let rawKey = String(pair).replacingOccurrences(of: "+", with: " ")
                let key = rawKey.removingPercentEncoding ?? rawKey
                if !key.isEmpty { items[key] = "" }
            }
        }
        return (path, items)
    }

    public static func expectedHTTPBodyLength(from raw: String) -> Int? {
        raw.split(whereSeparator: \.isNewline)
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}
