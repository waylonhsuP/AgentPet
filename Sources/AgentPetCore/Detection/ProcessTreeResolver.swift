import Foundation

/// A single entry in the OS process table with parent PID (`ppid`) linkage.
public struct ProcessTreeNode: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let comm: String
    public let args: String

    public init(pid: Int32, ppid: Int32, comm: String, args: String) {
        self.pid = pid
        self.ppid = ppid
        self.comm = comm
        self.args = args
    }

    public var commBasename: String {
        URL(fileURLWithPath: comm).lastPathComponent.lowercased()
    }
}

/// Resolves the hosting GUI application (Terminal emulator or Zed editor) for a CLI agent PID
/// by walking its `ppid` ancestry chain (including `tmux` client lookup).
public enum ProcessTreeResolver {
    /// Captures a snapshot of `ps -axo pid,ppid,comm,args`.
    public static func captureTable() -> [Int32: ProcessTreeNode] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid,ppid,comm,args"]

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
        return parse(output: output)
    }

    /// Parses stdout from `ps -axo pid,ppid,comm,args`.
    public static func parse(output: String) -> [Int32: ProcessTreeNode] {
        var table: [Int32: ProcessTreeNode] = [:]

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.drop(while: { $0.isWhitespace })
            if trimmed.isEmpty { continue }

            guard let pidEnd = trimmed.firstIndex(where: { $0.isWhitespace }) else { continue }
            guard let pid = Int32(trimmed[..<pidEnd]), pid > 0 else { continue }

            let afterPid = trimmed[pidEnd...].drop(while: { $0.isWhitespace })
            guard let ppidEnd = afterPid.firstIndex(where: { $0.isWhitespace }) else { continue }
            guard let ppid = Int32(afterPid[..<ppidEnd]), ppid >= 0 else { continue }

            let afterPpid = afterPid[ppidEnd...].drop(while: { $0.isWhitespace })
            if afterPpid.isEmpty { continue }

            let comm: String
            let args: String
            if let commEnd = afterPpid.firstIndex(where: { $0.isWhitespace }) {
                comm = String(afterPpid[..<commEnd])
                let argsSlice = afterPpid[commEnd...].drop(while: { $0.isWhitespace })
                args = argsSlice.isEmpty ? comm : String(argsSlice)
            } else {
                comm = String(afterPpid)
                args = comm
            }

            table[pid] = ProcessTreeNode(pid: pid, ppid: ppid, comm: comm, args: args)
        }

        return table
    }

    /// Walks up the `ppid` chain starting from `pid` (excluding `pid` itself).
    public static func ancestors(of pid: Int32, in table: [Int32: ProcessTreeNode]) -> [ProcessTreeNode] {
        var chain: [ProcessTreeNode] = []
        var visited: Set<Int32> = [pid]
        var currentPid = table[pid]?.ppid ?? 0

        for _ in 0..<24 {
            guard currentPid > 1, !visited.contains(currentPid), let node = table[currentPid] else {
                break
            }
            visited.insert(currentPid)
            chain.append(node)
            currentPid = node.ppid
        }

        return chain
    }

    /// Finds the PID of the hosting GUI app (`guiAppPids`) that owns `agentPid`.
    /// Handles both direct terminal/editor shells (e.g. `Zed -> zsh -> claude`)
    /// and detached `tmux` sessions by tracing attached `tmux` clients back to their host app.
    public static func findHostAppPid(
        for agentPid: Int32,
        guiAppPids: Set<Int32>,
        in table: [Int32: ProcessTreeNode],
        preferredTmuxSession: String? = nil
    ) -> Int32? {
        let directAncestors = ancestors(of: agentPid, in: table)

        if let directHost = directAncestors.first(where: { guiAppPids.contains($0.pid) }) {
            return directHost.pid
        }

        // If running inside tmux/screen (server parent is launchd PID 1), find the attached tmux client
        // whose ancestor is a running Terminal or Zed GUI application.
        let insideMultiplexer = directAncestors.contains { node in
            let base = node.commBasename
            return base == "tmux" || base.contains("tmux") || base == "screen"
        }

        if insideMultiplexer {
            let candidates = table.values.filter { node in
                let base = node.commBasename
                return base == "tmux" || base == "screen"
            }

            // Prefer the tmux client explicitly attached to this agent's session name (e.g. `tmux attach -t ap-...`).
            if let session = preferredTmuxSession, !session.isEmpty {
                for client in candidates where client.args.contains(session) {
                    if let host = ancestors(of: client.pid, in: table).first(where: { guiAppPids.contains($0.pid) }) {
                        return host.pid
                    }
                }
            }

            for client in candidates {
                if let host = ancestors(of: client.pid, in: table).first(where: { guiAppPids.contains($0.pid) }) {
                    return host.pid
                }
            }
        }

        return nil
    }
}
