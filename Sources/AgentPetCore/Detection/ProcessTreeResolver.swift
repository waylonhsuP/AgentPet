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

/// Resolves the hosting GUI application (Terminal emulator or IDE) for a CLI agent PID
/// by walking its `ppid` ancestry chain (including `tmux` client lookup).
public enum ProcessTreeResolver {
    public static func captureTable() -> [Int32: ProcessTreeNode] {
        guard let output = ShellRunner.output("/bin/ps", ["-axo", "pid,ppid,comm,args"]) else { return [:] }
        return parse(output: output)
    }

    public static func parse(output: String) -> [Int32: ProcessTreeNode] {
        var table: [Int32: ProcessTreeNode] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.drop(while: \.isWhitespace)
            guard let pidEnd = trimmed.firstIndex(where: \.isWhitespace),
                  let pid = Int32(trimmed[..<pidEnd]), pid > 0 else { continue }
            let afterPid = trimmed[pidEnd...].drop(while: \.isWhitespace)
            guard let ppidEnd = afterPid.firstIndex(where: \.isWhitespace),
                  let ppid = Int32(afterPid[..<ppidEnd]), ppid >= 0 else { continue }
            let afterPpid = afterPid[ppidEnd...].drop(while: \.isWhitespace)
            guard !afterPpid.isEmpty else { continue }

            let comm: String
            let args: String
            if let commEnd = afterPpid.firstIndex(where: \.isWhitespace) {
                comm = String(afterPpid[..<commEnd])
                let argsSlice = afterPpid[commEnd...].drop(while: \.isWhitespace)
                args = argsSlice.isEmpty ? comm : String(argsSlice)
            } else {
                comm = String(afterPpid)
                args = comm
            }
            table[pid] = ProcessTreeNode(pid: pid, ppid: ppid, comm: comm, args: args)
        }
        return table
    }

    public static func ancestors(of pid: Int32, in table: [Int32: ProcessTreeNode]) -> [ProcessTreeNode] {
        var chain: [ProcessTreeNode] = []
        var visited: Set<Int32> = [pid]
        var currentPid = table[pid]?.ppid ?? 0
        for _ in 0..<24 {
            guard currentPid > 1, visited.insert(currentPid).inserted, let node = table[currentPid] else { break }
            chain.append(node)
            currentPid = node.ppid
        }
        return chain
    }

    /// Returns all descendant process nodes of `rootPid` in bottom-up (deepest leaves first) order,
    /// safely handling any cycles in the OS process table snapshot.
    public static func descendants(of rootPid: Int32, in table: [Int32: ProcessTreeNode]) -> [ProcessTreeNode] {
        guard rootPid > 1 else { return [] }
        var childrenByParent: [Int32: [ProcessTreeNode]] = [:]
        for node in table.values where node.pid > 1 && node.ppid > 1 {
            childrenByParent[node.ppid, default: []].append(node)
        }
        var visited: Set<Int32> = [rootPid]
        var queue: [Int32] = [rootPid]
        var bfsOrder: [ProcessTreeNode] = []
        var head = 0
        while head < queue.count {
            let parentPid = queue[head]
            head += 1
            for child in childrenByParent[parentPid] ?? [] {
                if visited.insert(child.pid).inserted {
                    bfsOrder.append(child)
                    queue.append(child.pid)
                }
            }
        }
        return bfsOrder.reversed()
    }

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

        let isMultiplexer: (ProcessTreeNode) -> Bool = { $0.commBasename.contains("tmux") || $0.commBasename == "screen" }
        guard directAncestors.contains(where: isMultiplexer) else { return nil }

        let candidates = table.values.filter { $0.commBasename == "tmux" || $0.commBasename == "screen" }
        let ordered = (preferredTmuxSession?.isEmpty == false)
            ? candidates.filter { $0.args.contains(preferredTmuxSession!) } + candidates
            : Array(candidates)

        for client in ordered {
            if let host = ancestors(of: client.pid, in: table).first(where: { guiAppPids.contains($0.pid) }) {
                return host.pid
            }
        }
        return nil
    }
}
