import Foundation

/// A thread-safe counter for work done in `DispatchQueue.concurrentPerform`.
final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var messages: [String] = []

    func add(_ key: String, _ amount: Int = 1) {
        lock.withLock { counts[key, default: 0] += amount }
    }

    func note(_ message: String) {
        lock.withLock { messages.append(message) }
    }

    subscript(key: String) -> Int { lock.withLock { counts[key, default: 0] } }
    var notes: [String] { lock.withLock { messages } }
}
