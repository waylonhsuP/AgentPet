import Foundation

/// Read-only utilities for JSONL/log inspection, recursive log discovery, and shared provider status helpers.
public enum LogTailReader {
    public struct TailResult: Sendable {
        public let lines: [String]
        public let modificationDate: Date

        public init(lines: [String], modificationDate: Date) {
            self.lines = lines
            self.modificationDate = modificationDate
        }
    }

    static let ignoredExecutables: Set<String> = [
        "ps", "lsof", "grep", "egrep", "fgrep", "rg", "ag",
        "tail", "head", "cat", "less", "more", "awk", "sed",
        "vi", "vim", "nvim", "nano", "emacs", "code", "open",
        "sh", "zsh", "bash", "fish"
    ]

    static let waitingAfterTurnSeconds: TimeInterval = 30
    static let waitingForApprovalSeconds: TimeInterval = 180

    /// Reads at most `maxBytes` from the end of `url` along with its file modification time.
    public static func readTail(of url: URL, maxBytes: Int = 65_536) -> TailResult? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return TailResult(lines: [], modificationDate: mtime)
        }
        defer { try? handle.close() }

        let didSeek = fileSize > UInt64(maxBytes)
        do {
            if didSeek { try handle.seek(toOffset: fileSize - UInt64(maxBytes)) }
            guard let data = try handle.readToEnd(), !data.isEmpty else {
                return TailResult(lines: [], modificationDate: mtime)
            }
            var lines = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if didSeek && lines.count > 1 { lines.removeFirst() }
            return TailResult(lines: lines, modificationDate: mtime)
        } catch {
            return TailResult(lines: [], modificationDate: mtime)
        }
    }

    public static func parseJSONObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    public static func formatAge(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        if clamped < 60 { return "\(clamped)s 前" }
        if clamped < 3600 { return "\(clamped / 60)m 前" }
        return "\(clamped / 3600)h 前"
    }

    /// Recursively collects matching files up to `maxDepth` with their modification and creation dates.
    static func collectFiles(
        in directory: URL,
        maxDepth: Int,
        includeHidden: Bool = false,
        matching predicate: (URL) -> Bool
    ) -> [(url: URL, mtime: Date, creationDate: Date?)] {
        var results: [(url: URL, mtime: Date, creationDate: Date?)] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .creationDateKey]
        let keySet = Set(keys)
        func walk(_ dir: URL, depth: Int) {
            guard depth <= maxDepth else { return }
            let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: keys,
                options: options
            ) else { return }
            for url in items {
                let name = url.lastPathComponent
                if name == "." || name == ".." { continue }
                let vals = try? url.resourceValues(forKeys: keySet)
                if vals?.isDirectory == true {
                    walk(url, depth: depth + 1)
                } else if vals?.isRegularFile == true && predicate(url) {
                    results.append((
                        url: url,
                        mtime: vals?.contentModificationDate ?? .distantPast,
                        creationDate: vals?.creationDate
                    ))
                }
            }
        }
        walk(directory, depth: 0)
        return results
    }

    /// Shared status snapshot helper encoding common working -> waiting -> idle age tiers.
    static func timedSnapshot(
        age: TimeInterval,
        mtime: Date,
        source: String,
        workingWindow: TimeInterval = 0,
        workingDetail: String = "",
        waitingWindow: TimeInterval = 0,
        waitingDetail: String = ""
    ) -> AgentStatusSnapshot {
        let ageText = formatAge(age)
        if workingWindow > 0 && age < workingWindow {
            return AgentStatusSnapshot(state: .working, detail: "\(workingDetail)（\(ageText)）", source: source, lastActivity: mtime)
        }
        if waitingWindow > 0 && age < waitingWindow {
            return AgentStatusSnapshot(state: .waiting, detail: "\(waitingDetail)（\(ageText)）", source: source, lastActivity: mtime)
        }
        return AgentStatusSnapshot(state: .idle, detail: "已閒置（\(ageText)）", source: source, lastActivity: mtime)
    }

    static func inspectLogStatus(
        latestLog: URL?,
        process: ProcessEntry,
        isResumed: Bool,
        missingDetail: String,
        unreadableDetail: String,
        source: String,
        evaluate: ([String], Date) -> AgentStatusSnapshot
    ) -> AgentStatusSnapshot {
        guard let latestLog else {
            let isFresh = process.startedAt != nil && !isResumed
            return AgentStatusSnapshot(
                state: .idle,
                detail: isFresh ? "新對話待機中" : missingDetail,
                source: source,
                lastActivity: process.startedAt
            )
        }
        guard let tail = readTail(of: latestLog) else {
            return AgentStatusSnapshot(state: .idle, detail: unreadableDetail, source: source, lastActivity: nil)
        }
        return evaluate(tail.lines, tail.modificationDate)
    }
}
