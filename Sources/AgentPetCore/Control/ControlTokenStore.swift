import Foundation
import Darwin

/// Manages the local bearer token file (`~/.config/agentpet/control.token`, chmod `0600`)
/// used to authenticate control-plane requests to `LocalHookServer`.
public enum ControlTokenStore {
    public static var defaultTokenPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agentpet/control.token")
            .path
    }

    /// Generates a cryptographically strong random hex token (default: 32 bytes = 64 hex chars).
    public static func generateToken(byteCount: Int = 32) -> String {
        var rng = SystemRandomNumberGenerator()
        let count = max(16, byteCount)
        var hex = String()
        hex.reserveCapacity(count * 2)
        let alphabet: [Character] = Array("0123456789abcdef")
        for _ in 0..<count {
            let byte = UInt8.random(in: 0...255, using: &rng)
            hex.append(alphabet[Int(byte >> 4)])
            hex.append(alphabet[Int(byte & 0x0F)])
        }
        return hex
    }

    /// Atomically writes `token` to `path` with strict `0600` file permissions.
    public static func writeToken(_ token: String, to path: String = defaultTokenPath) throws {
        let targetURL = URL(fileURLWithPath: path)
        let parentURL = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let tmpPath = parentURL
            .appendingPathComponent(".control.token.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)")
            .path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Failed to create control token file at \(tmpPath)"
            ])
        }

        var writeError: Int32 = 0
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        let bytes = Array((token + "\n").utf8)
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    writeError = err
                    break
                } else {
                    writeError = EIO
                    break
                }
            }
        }
        Darwin.close(fd)

        if writeError != 0 {
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeError), userInfo: [
                NSLocalizedDescriptionKey: "Failed to write control token file"
            ])
        }

        if Darwin.rename(tmpPath, path) != 0 {
            let err = errno
            Darwin.unlink(tmpPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "Failed to install control token file at \(path)"
            ])
        }
        _ = Darwin.chmod(path, S_IRUSR | S_IWUSR)
    }

    /// Reads and trims the bearer token from `path`, returning `nil` if absent or empty.
    public static func readToken(from path: String = defaultTokenPath) -> String? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Removes the token file at `path`. If `expectedToken` is provided, only deletes when contents still match.
    public static func removeToken(at path: String = defaultTokenPath, matching expectedToken: String? = nil) {
        if let expectedToken {
            guard let current = readToken(from: path), current == expectedToken else { return }
        }
        _ = Darwin.unlink(path)
    }
}

/// Lightweight snapshot of a managed structured worker session for control-plane orchestration.
public struct ManagedSessionSummary: Equatable, Sendable {
    public let pid: Int32
    public let sessionId: String
    public let providerId: String
    public let directoryPath: String
    public let ownerPid: Int32?
    public let cliSessionId: String?

    public init(
        pid: Int32,
        sessionId: String,
        providerId: String,
        directoryPath: String,
        ownerPid: Int32? = nil,
        cliSessionId: String? = nil
    ) {
        self.pid = pid
        self.sessionId = sessionId
        self.providerId = providerId
        self.directoryPath = directoryPath
        self.ownerPid = ownerPid
        self.cliSessionId = cliSessionId
    }
}
