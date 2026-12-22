import Foundation

/// How the caller of a relocation stops it and hears how far it has got.
struct Monitor: Sendable {
    let isCancelled: @Sendable () -> Bool
    let progress: @Sendable (_ step: String, _ completed: Int, _ total: Int?) -> Void

    var scheduling: RelocationPriority?

    static let none = Monitor(isCancelled: { false }, progress: { _, _, _ in })

    func checkCancellation() throws {
        if isCancelled() { throw CancellationError() }
    }

    /// Counts the files of a step that goes through them in parallel, and tells the caller of
    /// every `stride` of them and of the last one. The caller hears one count at a time, in order.
    /// The caller is asked whether to stop once per `stride` files begun, not for each of them.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private let monitor: Monitor
        private let step: String
        private let total: Int
        private let stride: Int
        private var begun = 0
        private var completed = 0
        private var isStopped = false

        init(_ step: String, total: Int, monitor: Monitor, stride: Int = 256) {
            self.monitor = monitor
            self.step = step
            self.total = total
            self.stride = stride
            monitor.progress(step, 0, total)
        }

        /// Whether the next file is to be begun; false once the caller has cancelled.
        func begin() -> Bool {
            lock.withLock {
                if !isStopped, begun % stride == 0 { isStopped = monitor.isCancelled() }
                if !isStopped { begun += 1 }
                return !isStopped
            }
        }

        func advance() {
            lock.withLock {
                completed += 1
                if completed % stride == 0 || completed == total { monitor.progress(step, completed, total) }
            }
        }
    }
}
