import Foundation
import Darwin

/// Lightweight local IPC server reserved for future CLI hook notifications.
/// Listens on both a Unix domain socket (`/tmp/agentpet.sock`) and localhost-only HTTP (`127.0.0.1:17890`).
public final class LocalHookServer: @unchecked Sendable {
    public let socketPath: String
    public let httpPort: UInt16

    private let onEvent: @Sendable (HookEvent) -> Void
    private let queue = DispatchQueue(label: "com.agentpet.hookserver", qos: .utility, attributes: .concurrent)

    private var unixSource: DispatchSourceRead?
    private var httpSource: DispatchSourceRead?

    public init(
        socketPath: String = ProcessInfo.processInfo.environment["AGENTPET_SOCKET_PATH"] ?? "/tmp/agentpet.sock",
        httpPort: UInt16 = UInt16(ProcessInfo.processInfo.environment["AGENTPET_HTTP_PORT"] ?? "") ?? 17890,
        onEvent: @escaping @Sendable (HookEvent) -> Void
    ) {
        self.socketPath = socketPath
        self.httpPort = httpPort
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    public func start() {
        startUnixSocketListener()
        if httpPort > 0 {
            startHTTPListener()
        }
    }

    public func stop() {
        unixSource?.cancel()
        unixSource = nil
        httpSource?.cancel()
        httpSource = nil
        Darwin.unlink(socketPath)
    }

    // MARK: - Unix Domain Socket Listener

    private func startUnixSocketListener() {
        Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = Array(socketPath.utf8CString)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxPathLen else {
            Darwin.close(fd)
            return
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            pathBytes.withUnsafeBytes { src in
                dst.copyMemory(from: src)
            }
        }

        let bindStatus = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindStatus == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptLoop(listenFD: fd, mode: .unix)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        unixSource = source
    }

    // MARK: - Localhost HTTP Listener (127.0.0.1)

    private func startHTTPListener() {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = httpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian) // 127.0.0.1 strictly

        let bindStatus = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard bindStatus == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptLoop(listenFD: fd, mode: .http)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        httpSource = source
    }

    // MARK: - Connection Handling

    private enum Mode {
        case unix
        case http
    }

    private func acceptLoop(listenFD: Int32, mode: Mode) {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        while Darwin.poll(&pfd, 1, 0) > 0 {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                break
            }
            queue.async { [weak self] in
                self?.handleClient(fd: clientFD, mode: mode)
            }
        }
    }

    private func handleClient(fd: Int32, mode: Mode) {
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 16_384)
        var data = Data()

        let firstRead = Darwin.read(fd, &buffer, buffer.count)
        guard firstRead > 0 else { return }
        data.append(contentsOf: buffer[0..<firstRead])

        if mode == .http, let raw = String(data: data, encoding: .utf8),
           let expectedLength = Self.expectedHTTPBodyLength(from: raw),
           expectedLength > 0 {
            let separator = raw.contains("\r\n\r\n") ? "\r\n\r\n" : "\n\n"
            if let range = raw.range(of: separator) {
                var bodyBytes = raw[range.upperBound...].utf8.count
                while bodyBytes < expectedLength && data.count < 65_536 {
                    let more = Darwin.read(fd, &buffer, buffer.count)
                    if more <= 0 { break }
                    data.append(contentsOf: buffer[0..<more])
                    bodyBytes += more
                }
            }
        }

        switch mode {
        case .unix:
            handleUnixPayload(data, fd: fd)
        case .http:
            handleHTTPPayload(data, fd: fd)
        }
    }

    private func handleUnixPayload(_ data: Data, fd: Int32) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        var accepted = 0
        for line in text.split(whereSeparator: \.isNewline) {
            if let lineData = String(line).data(using: .utf8),
               let event = Self.decodeHookEvent(from: lineData) {
                onEvent(event)
                accepted += 1
            }
        }
        let reply = accepted > 0 ? "{\"ok\":true,\"accepted\":\(accepted)}\n" : "{\"ok\":false}\n"
        writeAll(reply, to: fd)
    }

    private func handleHTTPPayload(_ data: Data, fd: Int32) {
        guard let raw = String(data: data, encoding: .utf8),
              let parsed = Self.parseHTTPRequest(raw) else {
            writeHTTPResponse(status: "400 Bad Request", body: "{\"ok\":false,\"error\":\"invalid_http\"}", to: fd)
            return
        }

        if parsed.method == "GET" && parsed.path == "/health" {
            let body = "{\"ok\":true,\"socket\":\"\(socketPath)\",\"httpPort\":\(httpPort)}"
            writeHTTPResponse(status: "200 OK", body: body, to: fd)
            return
        }

        if parsed.method == "POST" && parsed.path == "/event" {
            if let event = Self.decodeHookEvent(from: parsed.body) {
                onEvent(event)
                writeHTTPResponse(status: "200 OK", body: "{\"ok\":true}", to: fd)
            } else {
                writeHTTPResponse(status: "400 Bad Request", body: "{\"ok\":false,\"error\":\"invalid_json\"}", to: fd)
            }
            return
        }

        writeHTTPResponse(status: "404 Not Found", body: "{\"ok\":false,\"error\":\"not_found\"}", to: fd)
    }

    private func writeHTTPResponse(status: String, body: String, to fd: Int32) {
        let bodyData = Data(body.utf8)
        let response = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n\(body)"
        writeAll(response, to: fd)
    }

    private func writeAll(_ string: String, to fd: Int32) {
        let bytes = Array(string.utf8)
        bytes.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            _ = Darwin.write(fd, base, bytes.count)
        }
    }

    // MARK: - Pure Parsing Helpers (Unit-Testable)

    public struct ParsedHTTPRequest: Equatable, Sendable {
        public let method: String
        public let path: String
        public let body: Data
    }

    public static func decodeHookEvent(from data: Data) -> HookEvent? {
        try? JSONDecoder().decode(HookEvent.self, from: data)
    }

    public static func parseHTTPRequest(_ raw: String) -> ParsedHTTPRequest? {
        let separator = raw.contains("\r\n\r\n") ? "\r\n\r\n" : "\n\n"
        guard let range = raw.range(of: separator) else {
            // Allow header-only GET requests without trailing body.
            let lines = raw.split(whereSeparator: \.isNewline)
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            return ParsedHTTPRequest(method: String(parts[0]), path: String(parts[1]), body: Data())
        }

        let headerBlock = raw[..<range.lowerBound]
        let bodyString = String(raw[range.upperBound...])
        guard let requestLine = headerBlock.split(whereSeparator: \.isNewline).first else {
            return nil
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        return ParsedHTTPRequest(
            method: String(parts[0]),
            path: String(parts[1]),
            body: Data(bodyString.utf8)
        )
    }

    public static func expectedHTTPBodyLength(from raw: String) -> Int? {
        for line in raw.split(whereSeparator: \.isNewline) {
            if line.lowercased().hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return Int(value)
            }
        }
        return nil
    }
}
