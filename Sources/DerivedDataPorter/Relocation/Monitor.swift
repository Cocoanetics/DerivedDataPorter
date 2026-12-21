import Foundation

/// How the caller of a relocation stops it and hears how far it has got.
struct Monitor: Sendable {
    let isCancelled: @Sendable () -> Bool
    let progress: @Sendable (_ step: String, _ completed: Int, _ total: Int?) -> Void

    static let none = Monitor(isCancelled: { false }, progress: { _, _, _ in })

    func checkCancellation() throws {
        if isCancelled() { throw CancellationError() }
    }

    /// Counts the files of a step that goes through them in parallel, and tells the caller of
    /// every `stride` of them and of the last one. The caller hears one count at a time, in order.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private let monitor: Monitor
        private let step: String
        private let total: Int
        private let stride: Int
        private var completed = 0

        init(_ step: String, total: Int, monitor: Monitor, stride: Int = 256) {
            self.monitor = monitor
            self.step = step
            self.total = total
            self.stride = stride
            monitor.progress(step, 0, total)
        }

        func advance() {
            lock.withLock {
                completed += 1
                if completed % stride == 0 || completed == total { monitor.progress(step, completed, total) }
            }
        }
    }
}
