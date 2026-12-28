import Foundation

/// Resolves current working directories (cwd) for a batch of PIDs using `lsof`.
public struct CwdResolver: Sendable {
    public init() {}

    public func resolveCwds(for pids: [Int32]) -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }
        let lsofPath = FileManager.default.isExecutableFile(atPath: "/usr/sbin/lsof") ? "/usr/sbin/lsof" : "/usr/bin/lsof"
        guard let output = ShellRunner.output(lsofPath, ["-a", "-d", "cwd", "-Fn", "-p", pids.map(String.init).joined(separator: ",")]) else {
            return [:]
        }
        return Self.parse(lsofOutput: output)
    }

    public static func parse(lsofOutput: String) -> [Int32: String] {
        var result: [Int32: String] = [:]
        var currentPid: Int32?
        for rawLine in lsofOutput.split(whereSeparator: \.isNewline) {
            guard let prefix = rawLine.first else { continue }
            let value = String(rawLine.dropFirst())
            if prefix == "p" {
                currentPid = Int32(value)
            } else if prefix == "n", let pid = currentPid, !value.isEmpty {
                result[pid] = value
            }
        }
        return result
    }

    public static func projectLabel(for cwd: String?, fallbackPid: Int32) -> String {
        guard let cwd, !cwd.isEmpty else { return "pid:\(fallbackPid)" }
        let cleaned = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        if cleaned == "/" { return "/" }
        let name = URL(fileURLWithPath: cleaned).lastPathComponent
        return name.isEmpty ? "pid:\(fallbackPid)" : name
    }
}
