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

    deinit { stop() }

    public func start() {
        unixSource = startUnixListener()
        if httpPort > 0 { httpSource = startHTTPListener() }
    }

    public func stop() {
        unixSource?.cancel(); unixSource = nil
        httpSource?.cancel(); httpSource = nil
        Darwin.unlink(socketPath)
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
        addr.sin_port = httpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else { Darwin.close(fd); return nil }
        return makeAcceptSource(fd: fd, mode: .http)
    }

    private func handleClient(fd: Int32, mode: Mode) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 16_384)
        let firstRead = Darwin.read(fd, &buffer, buffer.count)
        guard firstRead > 0 else { return }
        var data = Data(buffer[0..<firstRead])

        if mode == .http, let raw = String(data: data, encoding: .utf8),
           let expected = Self.expectedHTTPBodyLength(from: raw), expected > 0,
           let range = raw.range(of: raw.contains("\r\n\r\n") ? "\r\n\r\n" : "\n\n") {
            var bodyBytes = raw[range.upperBound...].utf8.count
            while bodyBytes < expected && data.count < 65_536 {
                let more = Darwin.read(fd, &buffer, buffer.count)
                if more <= 0 { break }
                data.append(contentsOf: buffer[0..<more])
                bodyBytes += more
            }
        }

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
                writeHTTP("400 Bad Request", "{\"ok\":false,\"error\":\"invalid_http\"}", to: fd); return
            }
            if req.method == "GET" && req.path == "/health" {
                writeHTTP("200 OK", "{\"ok\":true,\"socket\":\"\(socketPath)\",\"httpPort\":\(httpPort)}", to: fd)
            } else if req.method == "POST" && req.path == "/event" {
                if let event = Self.decodeHookEvent(from: req.body) {
                    onEvent(event); writeHTTP("200 OK", "{\"ok\":true}", to: fd)
                } else {
                    writeHTTP("400 Bad Request", "{\"ok\":false,\"error\":\"invalid_json\"}", to: fd)
                }
            } else {
                writeHTTP("404 Not Found", "{\"ok\":false,\"error\":\"not_found\"}", to: fd)
            }
        }
    }

    private func writeHTTP(_ status: String, _ body: String, to fd: Int32) {
        writeAll("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)", to: fd)
    }

    private func writeAll(_ string: String, to fd: Int32) {
        let bytes = Array(string.utf8)
        bytes.withUnsafeBytes { if let base = $0.baseAddress { _ = Darwin.write(fd, base, bytes.count) } }
    }

    public struct ParsedHTTPRequest: Equatable, Sendable {
        public let method: String
        public let path: String
        public let body: Data
    }

    public static func decodeHookEvent(from data: Data) -> HookEvent? {
        try? JSONDecoder().decode(HookEvent.self, from: data)
    }

    public static func parseHTTPRequest(_ raw: String) -> ParsedHTTPRequest? {
        let sep = raw.contains("\r\n\r\n") ? "\r\n\r\n" : "\n\n"
        let headerPart = raw.range(of: sep).map { raw[..<$0.lowerBound] } ?? raw[...]
        let bodyString = raw.range(of: sep).map { String(raw[$0.upperBound...]) } ?? ""
        guard let firstLine = headerPart.split(whereSeparator: \.isNewline).first else { return nil }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        return ParsedHTTPRequest(method: String(parts[0]), path: String(parts[1]), body: Data(bodyString.utf8))
    }

    public static func expectedHTTPBodyLength(from raw: String) -> Int? {
        raw.split(whereSeparator: \.isNewline)
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}
