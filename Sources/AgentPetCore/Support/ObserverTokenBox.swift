import Foundation

/// Thread-safe one-shot UUID token holder used by `@MainActor` objects to unregister
/// observer callbacks safely from `nonisolated deinit`.
internal final class ObserverTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UUID?

    init(_ initial: UUID? = nil) {
        self.token = initial
    }

    func set(_ newToken: UUID?) {
        lock.withLock {
            token = newToken
        }
    }

    func take() -> UUID? {
        lock.withLock {
            let existing = token
            token = nil
            return existing
        }
    }
}
