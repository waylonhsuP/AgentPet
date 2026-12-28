import Foundation

/// Read-only utility for inspecting the tail of large JSONL/text log files and their mtime.
public enum LogTailReader {
    /// Result of a read-only tail inspection.
    public struct TailResult: Sendable {
        public let lines: [String]
        public let modificationDate: Date

        public init(lines: [String], modificationDate: Date) {
            self.lines = lines
            self.modificationDate = modificationDate
        }
    }

    /// Reads at most `maxBytes` from the end of `url` along with its file modification time.
    /// Never modifies or locks the file.
    public static func readTail(of url: URL, maxBytes: Int = 65_536) -> TailResult? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }

        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return TailResult(lines: [], modificationDate: mtime)
        }
        defer { try? handle.close() }

        let readOffset: UInt64
        let didSeek: Bool
        if fileSize > UInt64(maxBytes) {
            readOffset = fileSize - UInt64(maxBytes)
            didSeek = true
        } else {
            readOffset = 0
            didSeek = false
        }

        do {
            if didSeek {
                try handle.seek(toOffset: readOffset)
            }
            guard let data = try handle.readToEnd(), !data.isEmpty else {
                return TailResult(lines: [], modificationDate: mtime)
            }
            let text = String(decoding: data, as: UTF8.self)
            var lines = text
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

            // Drop the first line if we started mid-file and it might be truncated.
            if didSeek && lines.count > 1 {
                lines.removeFirst()
            }
            return TailResult(lines: lines, modificationDate: mtime)
        } catch {
            return TailResult(lines: [], modificationDate: mtime)
        }
    }

    /// Parses a JSON line into a dictionary if valid.
    public static func parseJSONObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    /// Formats a relative age like "3s 前" or "2m 前" for tooltip display.
    public static func formatAge(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        if clamped < 60 {
            return "\(clamped)s 前"
        } else if clamped < 3600 {
            return "\(clamped / 60)m 前"
        } else {
            return "\(clamped / 3600)h 前"
        }
    }
}
