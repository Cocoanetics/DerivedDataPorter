import Foundation

/// All relocations in a host process share these utility workers. Chunking keeps a large tree
/// from creating one operation per file, while leaving cores available to compilers.
///
/// The calling thread works through the chunks itself, and helpers only join while a worker is
/// free. Nobody ever waits for a thread that has not started yet: a caller waits only for a
/// worker that is running a chunk, and a worker never waits while it holds its place. That
/// keeps the limit free of deadlocks when every thread of a pool is a caller.
enum ScanPool {
    static let workerCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    private static let chunkSize = 128
    private static let workers = Workers(limit: workerCount)

    static func perform(iterations: Int, body: @escaping @Sendable (Int) -> Void) {
        let chunks = (iterations + chunkSize - 1) / chunkSize
        // Work started from a chunk already counts against the limit.
        guard chunks > 0, !Workers.isWorking else {
            for index in 0..<iterations { body(index) }
            return
        }
        let job = Job(iterations: iterations, chunks: chunks, body: body)
        for _ in 0..<min(workerCount, chunks) - 1 {
            DispatchQueue.global(qos: .utility).async { job.help(workers) }
        }
        while workers.acquire(waiting: true) {
            defer { workers.release() }
            guard job.runNextChunk() else { break }
        }
        job.close()
    }

    /// Places for workers across all jobs.
    private final class Workers: @unchecked Sendable {
        private static let key = "DerivedDataPorter.ScanPool.working"
        private let condition = NSCondition()
        private let limit: Int
        private var busy = 0

        init(limit: Int) { self.limit = limit }

        static var isWorking: Bool { Thread.current.threadDictionary[key] != nil }

        /// Takes a place; waits for one only if `waiting`, which is never while holding one.
        func acquire(waiting: Bool) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while busy >= limit {
                guard waiting else { return false }
                condition.wait()
            }
            busy += 1
            Thread.current.threadDictionary[Self.key] = true
            return true
        }

        func release() {
            Thread.current.threadDictionary[Self.key] = nil
            condition.lock()
            busy -= 1
            condition.signal()
            condition.unlock()
        }
    }

    private final class Job: @unchecked Sendable {
        private let condition = NSCondition()
        private let iterations: Int
        private let chunks: Int
        private let body: @Sendable (Int) -> Void
        private var next = 0
        private var helping = 0
        private var isClosed = false

        init(iterations: Int, chunks: Int, body: @escaping @Sendable (Int) -> Void) {
            self.iterations = iterations
            self.chunks = chunks
            self.body = body
        }

        /// Runs one chunk; false once every chunk has been taken.
        func runNextChunk() -> Bool {
            condition.lock()
            let chunk = next
            if chunk < chunks { next += 1 }
            condition.unlock()
            guard chunk < chunks else { return false }
            let start = chunk * ScanPool.chunkSize
            for index in start..<min(start + ScanPool.chunkSize, iterations) { body(index) }
            return true
        }

        /// A helper joins only while the job is open and a place is free, and leaves when either ends.
        func help(_ workers: Workers) {
            condition.lock()
            guard !isClosed else {
                condition.unlock()
                return
            }
            helping += 1
            condition.unlock()
            while workers.acquire(waiting: false) {
                defer { workers.release() }
                guard runNextChunk() else { break }
            }
            condition.lock()
            helping -= 1
            condition.broadcast()
            condition.unlock()
        }

        /// Turns away helpers that have not started and waits for the ones running a chunk.
        func close() {
            condition.lock()
            isClosed = true
            while helping > 0 { condition.wait() }
            condition.unlock()
        }
    }
}
