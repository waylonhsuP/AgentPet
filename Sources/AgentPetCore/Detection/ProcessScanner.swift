import Foundation

/// Scans active OS processes using `ps -axo pid,comm,args`.
public struct ProcessScanner: Sendable {
    public init() {}

    /// Runs `/bin/ps -axo pid,comm,args` and returns parsed process entries.
    public func scan() -> [ProcessEntry] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid,comm,args"]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return []
        }

        // Read before waitUntilExit to avoid pipe buffer deadlocks on large process tables.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let output = String(data: data, encoding: .utf8) else {
            return []
        }
        return Self.parse(output: output)
    }

    /// Parses raw stdout from `ps -axo pid,comm,args`.
    public static func parse(output: String) -> [ProcessEntry] {
        var entries: [ProcessEntry] = []
        let selfPid = ProcessInfo.processInfo.processIdentifier

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.drop(while: { $0.isWhitespace })
            if trimmed.isEmpty { continue }

            // Extract PID (first whitespace-delimited token).
            guard let pidEnd = trimmed.firstIndex(where: { $0.isWhitespace }) else {
                continue
            }
            let pidString = String(trimmed[..<pidEnd])
            guard let pid = Int32(pidString), pid > 0, pid != selfPid else {
                // Skips header line ("PID ...") and our own process.
                continue
            }

            let afterPid = trimmed[pidEnd...].drop(while: { $0.isWhitespace })
            if afterPid.isEmpty { continue }

            // Extract `comm` and `args`.
            // Standard CLI processes have no spaces in `comm`; `.app/Contents/` paths may contain spaces,
            // in which case `args` still holds the full invocation string.
            let comm: String
            let args: String
            if let commEnd = afterPid.firstIndex(where: { $0.isWhitespace }) {
                comm = String(afterPid[..<commEnd])
                let argsSlice = afterPid[commEnd...].drop(while: { $0.isWhitespace })
                args = argsSlice.isEmpty ? comm : String(argsSlice)
            } else {
                comm = String(afterPid)
                args = comm
            }

            entries.append(ProcessEntry(pid: pid, comm: comm, args: args))
        }

        return entries
    }
}
