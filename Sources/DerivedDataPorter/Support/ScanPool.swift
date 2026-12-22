import Foundation

/// All relocations in a host process share these workers, one per active core: a single
/// relocation uses them all, and several share them. Their work waits on the disk about as often
/// as it computes, so fewer left cores idle. Chunking keeps a large tree from creating one
/// operation per file.
///
/// The calling thread works through the chunks itself, and helpers only join while a worker is
/// free. Nobody ever waits for a thread that has not started yet: a caller waits only for a
/// worker that is running a chunk, and a worker never waits while it holds its place. That
/// keeps the limit free of deadlocks when every thread of a pool is a caller.
///
/// A background job takes no place while a foreground job is open, so it never slows one down
/// by more than the chunks it is already running. Helpers wait, holding nothing, for places that
/// are bound to come to their job: a foreground helper for those background chunks, a background
/// helper for the end of foreground work. They leave once their job has no chunk left.
enum ScanPool {
    enum Priority: Sendable {
        case foreground
        case background

        /// The QoS helpers run at: the caller's own, so the caller decides how hard a relocation
        /// may push. Helpers that always asked for utility QoS were kept mostly on the efficiency
        /// cores: relocating an 11 GB SwiftPM build on a Mac Studio took about three times as long
        /// as at user-initiated QoS (files 53 s instead of 12 s), whatever the caller wanted.
        /// A process that runs relocations alongside compilers can run them at background QoS.
        ///
        /// All jobs in a process share one limit of places, and a job waiting for a place does not
        /// raise the QoS of the threads holding them. So when callers at different QoS relocate at
        /// the same time, the slowest one sets the pace: a user-initiated relocation may wait for
        /// chunks that helpers of a background-QoS relocation run under heavy throttling.
        ///
        /// Background jobs (index preparation) always run at utility, whatever the caller's QoS:
        /// never above it, so they yield to relocations, and never below it, so a relocation that
        /// waits for the places they hold is not held up by throttled threads.
        func helperQoS(caller: qos_class_t = qos_class_self()) -> DispatchQoS.QoSClass {
            switch self {
            case .foreground:
                let own = DispatchQoS.QoSClass(rawValue: caller) ?? .default
                return own == .unspecified ? .default : own
            case .background: return .utility
            }
        }
    }

    static let workerCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
    /// The places every relocation of the process shares.
    static let shared = Workers(limit: workerCount)

    /// Runs `body` for each index, on up to as many threads as `workers` has places. Tests pass
    /// places of their own, so that what they measure is not shared with other tests.
    static func perform(
        iterations: Int, priority: Priority = .foreground, workers: Workers = shared,
        scheduling: RelocationPriority? = nil, chunkSize: Int = 128,
        body: @escaping @Sendable (Int) -> Void
    ) {
        let chunks = (iterations + chunkSize - 1) / chunkSize
        // Work started from a chunk already counts against the limit.
        guard chunks > 0, !Workers.isWorking else {
            for index in 0..<iterations { body(index) }
            return
        }
        if priority == .foreground { workers.beginForeground() }
        defer { if priority == .foreground { workers.endForeground() } }
        // The enclosing relocation restores the caller's QoS on return. Keep any raise
        // here for the serial work between pool phases as well.
        if let scheduling { pthread_set_qos_class_self_np(scheduling.qos.rawValue, 0) }
        let job = Job(
            iterations: iterations, chunks: chunks, priority: priority, scheduling: scheduling,
            chunkSize: chunkSize, body: body)
        let helperQoS = priority.helperQoS()
        for _ in 0..<(scheduling == nil ? min(workers.limit, chunks) - 1 : 0) {
            DispatchQueue.global(qos: helperQoS).async { job.help(workers) }
        }
        while job.waitForCapacity() {
            if let scheduling {
                scheduling.applyToCaller()
                job.addHelpers(workers)
            }
            guard workers.acquire(for: priority, waiting: true) else { break }
            defer { workers.release(for: priority) }
            // Capacity may have changed while acquiring the shared place. Retry without
            // holding it if another worker took the last place allowed to this job.
            _ = job.runNextChunk()
        }
        job.close()
    }

    /// Module tasks keep their existing dispatch behavior unless a caller supplies controls.
    static func concurrentPerform(
        iterations: Int, scheduling: RelocationPriority?, body: @escaping @Sendable (Int) -> Void
    ) {
        if let scheduling {
            perform(iterations: iterations, scheduling: scheduling, chunkSize: 1, body: body)
        } else {
            DispatchQueue.concurrentPerform(iterations: iterations, execute: body)
        }
    }

    /// Places for workers across all jobs.
    final class Workers: @unchecked Sendable {
        private static let key = "DerivedDataPorter.ScanPool.working"
        private let condition = NSCondition()
        let limit: Int
        private var busy = 0
        private var busyInBackground = 0
        private var foreground = 0

        /// Enqueues without waiting for the helper to start. Tests can hold queued work here.
        let enqueue: @Sendable (DispatchQoS.QoSClass, @escaping @Sendable () -> Void) -> Void

        init(
            limit: Int,
            enqueue: @escaping @Sendable (DispatchQoS.QoSClass, @escaping @Sendable () -> Void) -> Void = { qos, body in
                DispatchQueue.global(qos: qos).async(execute: body)
            }
        ) {
            self.limit = limit
            self.enqueue = enqueue
        }

        static var isWorking: Bool { Thread.current.threadDictionary[key] != nil }

        /// Counts a foreground job from before it takes its first place until all its workers left.
        func beginForeground() {
            condition.lock()
            foreground += 1
            condition.unlock()
        }

        func endForeground() {
            condition.lock()
            foreground -= 1
            condition.broadcast()
            condition.unlock()
        }

        /// Takes a place; waits for one only if `waiting`, which is never while holding one.
        /// A background job gets none while a foreground job is open. A helper also waits, holding
        /// nothing, while the place it needs is bound to come to it, and leaves once `wanted` is false.
        func acquire(for priority: Priority, waiting: Bool, while wanted: () -> Bool = { true }) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while busy >= limit || (priority == .background && foreground > 0) {
                // Background work takes no new place while foreground work is open, so each one
                // it holds goes to foreground work, and foreground work in turn ends.
                let comesBack =
                    switch priority {
                    case .foreground: busyInBackground > 0
                    case .background: foreground > 0
                    }
                guard waiting || comesBack, wanted() else { return false }
                condition.wait()
            }
            busy += 1
            if priority == .background { busyInBackground += 1 }
            Thread.current.threadDictionary[Self.key] = true
            return true
        }

        func release(for priority: Priority) {
            Thread.current.threadDictionary[Self.key] = nil
            condition.lock()
            busy -= 1
            if priority == .background { busyInBackground -= 1 }
            // Waiters of either priority may be asleep, and only some of them can take the place.
            condition.broadcast()
            condition.unlock()
        }
    }

    private final class Job: @unchecked Sendable {
        private let condition = NSCondition()
        private let iterations: Int
        private let chunks: Int
        private let priority: Priority
        private let scheduling: RelocationPriority?
        private let chunkSize: Int
        private var active = 0
        private var submitted: [UInt32: Int] = [:]
        private let body: @Sendable (Int) -> Void
        private var next = 0
        private var helping = 0
        private var isClosed = false

        init(
            iterations: Int, chunks: Int, priority: Priority, scheduling: RelocationPriority?,
            chunkSize: Int, body: @escaping @Sendable (Int) -> Void
        ) {
            self.iterations = iterations
            self.chunks = chunks
            self.priority = priority
            self.body = body
            self.scheduling = scheduling
            self.chunkSize = chunkSize
        }

        /// The caller waits for this job while holding no shared worker place. A chunk may
        /// still be taken by a helper before the caller acquires one, so runNextChunk rechecks.
        func waitForCapacity() -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while let scheduling, active >= (scheduling.maximumWorkers ?? Int.max), next < chunks {
                condition.wait()
            }
            return next < chunks
        }

        /// Runs one chunk without waiting; false when exhausted, capped or at stale helper QoS.
        func runNextChunk(helperQoS: DispatchQoS.QoSClass? = nil) -> Bool {
            condition.lock()
            if let scheduling {
                if active >= (scheduling.maximumWorkers ?? Int.max)
                    || (helperQoS != nil && helperQoS != scheduling.qos)
                {
                    condition.unlock()
                    return false
                }
                if helperQoS == nil { scheduling.applyToCaller() }
            }
            let chunk = next
            if chunk < chunks {
                next += 1
                active += 1
            }
            condition.unlock()
            guard chunk < chunks else { return false }
            defer {
                condition.lock()
                active -= 1
                condition.broadcast()
                condition.unlock()
            }
            let start = chunk * chunkSize
            for index in start..<min(start + chunkSize, iterations) { body(index) }
            return true
        }

        private var hasChunksLeft: Bool {
            condition.lock()
            defer { condition.unlock() }
            return next < chunks
        }

        /// Reserve queued helpers so a fast caller cannot flood the dispatch queue.
        func addHelpers(_ workers: Workers) {
            guard let scheduling else { return }
            condition.lock()
            defer { condition.unlock() }
            let wanted = min(workers.limit, scheduling.maximumWorkers ?? workers.limit, chunks - next)
            let qos = scheduling.qos
            let key = qos.rawValue.rawValue
            // Blocks at an older QoS may remain queued indefinitely. They cannot reserve
            // places for the current QoS and will be turned away when they eventually start.
            while !isClosed, submitted[key, default: 0] + helping < wanted - 1 {
                submitted[key, default: 0] += 1
                workers.enqueue(qos) { self.help(workers, qos: qos) }
            }
        }

        /// A helper joins only while the job is open. It leaves once no chunk is left, or once no place
        /// is free or bound to come to its job (see `Workers.acquire`).
        func help(_ workers: Workers, qos: DispatchQoS.QoSClass? = nil) {
            condition.lock()
            if let qos { submitted[qos.rawValue.rawValue, default: 0] -= 1 }
            guard !isClosed, qos == nil || qos == scheduling?.qos else {
                condition.unlock()
                return
            }
            helping += 1
            condition.unlock()
            // The last chunk is taken by a worker whose release wakes a helper waiting here.
            while workers.acquire(for: priority, waiting: false, while: { hasChunksLeft }) {
                defer { workers.release(for: priority) }
                guard runNextChunk(helperQoS: qos) else { break }
            }
            condition.lock()
            helping -= 1
            condition.broadcast()
            condition.unlock()
            if let qos, qos != scheduling?.qos { addHelpers(workers) }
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
