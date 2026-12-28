import Foundation

/// Scans active OS processes using `ps -axo pid,etime,comm,args`.
public struct ProcessScanner: Sendable {
    public init() {}

    public func scan(now: Date = Date()) -> [ProcessEntry] {
        guard let output = ShellRunner.output("/bin/ps", ["-axo", "pid,etime,comm,args"]) else { return [] }
        return Self.parse(output: output, now: now)
    }

    /// Parses raw stdout from `ps -axo pid,etime,comm,args` (also backwards-compatible with `pid,comm,args`).
    public static func parse(output: String, now: Date = Date()) -> [ProcessEntry] {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        return output.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let trimmed = rawLine.drop(while: \.isWhitespace)
            guard let pidEnd = trimmed.firstIndex(where: \.isWhitespace),
                  let pid = Int32(trimmed[..<pidEnd]), pid > 0, pid != selfPid else { return nil }

            var cursor = trimmed[pidEnd...].drop(while: \.isWhitespace)
            guard !cursor.isEmpty else { return nil }

            var startedAt: Date?
            if let tokenEnd = cursor.firstIndex(where: \.isWhitespace),
               let elapsed = parseElapsedSeconds(String(cursor[..<tokenEnd])) {
                startedAt = now.addingTimeInterval(-elapsed)
                cursor = cursor[tokenEnd...].drop(while: \.isWhitespace)
            }
            guard !cursor.isEmpty else { return nil }

            let comm: String
            let args: String
            if let commEnd = cursor.firstIndex(where: \.isWhitespace) {
                comm = String(cursor[..<commEnd])
                let argsSlice = cursor[commEnd...].drop(while: \.isWhitespace)
                args = argsSlice.isEmpty ? comm : String(argsSlice)
            } else {
                comm = String(cursor)
                args = comm
            }
            return ProcessEntry(pid: pid, comm: comm, args: args, startedAt: startedAt)
        }
    }

    /// Parses BSD/macOS `ps` `etime` format (`MM:SS`, `HH:MM:SS`, or `DD-HH:MM:SS`) into seconds.
    public static func parseElapsedSeconds(_ raw: String) -> TimeInterval? {
        guard raw.contains(":"),
              raw.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ":" || $0 == "-") }) else { return nil }
        var days: Double = 0
        var timePart = raw
        if let dashIndex = raw.firstIndex(of: "-") {
            guard let d = Double(raw[..<dashIndex]) else { return nil }
            days = d
            timePart = String(raw[raw.index(after: dashIndex)...])
        }
        let comps = timePart.split(separator: ":").compactMap { Double($0) }
        switch comps.count {
        case 2: return days * 86_400 + comps[0] * 60 + comps[1]
        case 3: return days * 86_400 + comps[0] * 3600 + comps[1] * 60 + comps[2]
        default: return nil
        }
    }
}
