import Foundation

/// Scans active OS processes using `ps -axo pid,etime,comm,args`.
public struct ProcessScanner: Sendable {
    public init() {}

    /// Runs `/bin/ps -axo pid,etime,comm,args` and returns parsed process entries including process start times.
    public func scan(now: Date = Date()) -> [ProcessEntry] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid,etime,comm,args"]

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
        return Self.parse(output: output, now: now)
    }

    /// Parses raw stdout from `ps -axo pid,etime,comm,args` (also backwards-compatible with `pid,comm,args`).
    public static func parse(output: String, now: Date = Date()) -> [ProcessEntry] {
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

            var cursor = trimmed[pidEnd...].drop(while: { $0.isWhitespace })
            if cursor.isEmpty { continue }

            // Optional ELAPSED (`etime`) column: `MM:SS`, `HH:MM:SS`, or `DD-HH:MM:SS`.
            var startedAt: Date?
            if let tokenEnd = cursor.firstIndex(where: { $0.isWhitespace }) {
                let maybeEtime = String(cursor[..<tokenEnd])
                if let elapsed = parseElapsedSeconds(maybeEtime) {
                    startedAt = now.addingTimeInterval(-elapsed)
                    cursor = cursor[tokenEnd...].drop(while: { $0.isWhitespace })
                }
            }
            if cursor.isEmpty { continue }

            // Extract `comm` and `args`.
            let comm: String
            let args: String
            if let commEnd = cursor.firstIndex(where: { $0.isWhitespace }) {
                comm = String(cursor[..<commEnd])
                let argsSlice = cursor[commEnd...].drop(while: { $0.isWhitespace })
                args = argsSlice.isEmpty ? comm : String(argsSlice)
            } else {
                comm = String(cursor)
                args = comm
            }

            entries.append(ProcessEntry(pid: pid, comm: comm, args: args, startedAt: startedAt))
        }

        return entries
    }

    /// Parses BSD/macOS `ps` `etime` format (`MM:SS`, `HH:MM:SS`, or `DD-HH:MM:SS`) into seconds.
    public static func parseElapsedSeconds(_ raw: String) -> TimeInterval? {
        guard raw.contains(":") else { return nil }
        // Only digits, `-`, and `:` are valid in `etime`.
        for ch in raw {
            if !(ch.isASCII && (ch.isNumber || ch == ":" || ch == "-")) {
                return nil
            }
        }

        var days: Double = 0
        var timePart = raw
        if let dashIndex = raw.firstIndex(of: "-") {
            let dayStr = String(raw[..<dashIndex])
            guard let d = Double(dayStr) else { return nil }
            days = d
            timePart = String(raw[raw.index(after: dashIndex)...])
        }

        let comps = timePart.split(separator: ":").compactMap { Double($0) }
        switch comps.count {
        case 2:
            return days * 86_400 + comps[0] * 60 + comps[1]
        case 3:
            return days * 86_400 + comps[0] * 3600 + comps[1] * 60 + comps[2]
        default:
            return nil
        }
    }
}
