import Foundation

/// Resolves current working directories (cwd) for a batch of PIDs using `lsof`.
public struct CwdResolver: Sendable {
    public init() {}

    /// Fetches `cwd` for all given PIDs in a single lightweight `lsof` invocation.
    public func resolveCwds(for pids: [Int32]) -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }

        let lsofPath = FileManager.default.isExecutableFile(atPath: "/usr/sbin/lsof")
            ? "/usr/sbin/lsof"
            : "/usr/bin/lsof"

        let pidList = pids.map(String.init).joined(separator: ",")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsofPath)
        // -a: AND predicates, -d cwd: only current working directory fd, -Fn: machine-readable output
        process.arguments = ["-a", "-d", "cwd", "-Fn", "-p", pidList]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return [:]
        }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let output = String(data: data, encoding: .utf8) else {
            return [:]
        }
        return Self.parse(lsofOutput: output)
    }

    /// Parses machine-readable `lsof -Fn` output (`p<pid>`, `fcwd`, `n<path>`).
    public static func parse(lsofOutput: String) -> [Int32: String] {
        var result: [Int32: String] = [:]
        var currentPid: Int32?

        for rawLine in lsofOutput.split(whereSeparator: \.isNewline) {
            guard let prefix = rawLine.first else { continue }
            let value = String(rawLine.dropFirst())

            switch prefix {
            case "p":
                currentPid = Int32(value)
            case "n":
                if let pid = currentPid, !value.isEmpty {
                    result[pid] = value
                }
            default:
                continue
            }
        }

        return result
    }

    /// Extracts the last directory name from a cwd path to display underneath the character.
    public static func projectLabel(for cwd: String?, fallbackPid: Int32) -> String {
        guard let cwd, !cwd.isEmpty else {
            return "pid:\(fallbackPid)"
        }
        let cleaned = cwd.count > 1 && cwd.hasSuffix("/")
            ? String(cwd.dropLast())
            : cwd
        if cleaned == "/" {
            return "/"
        }
        let name = URL(fileURLWithPath: cleaned).lastPathComponent
        return name.isEmpty ? "pid:\(fallbackPid)" : name
    }
}
