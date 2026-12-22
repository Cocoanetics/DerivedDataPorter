import Foundation
import Testing

@testable import DerivedDataPorter

/// Serialized: several tests here wait, on a thread of Swift's cooperative pool, for work they
/// sent to a global queue. On a machine with as few cores as the pool has threads, the system
/// starts no thread for that work while the cooperative ones wait, and three such tests at once
/// stopped the whole run on a three-core CI runner.
@Suite("Shared scan workers", .serialized)
struct ScanPoolTests {
    /// Each test runs its jobs on places of its own: the shared ones are taken by the other tests
    /// running meanwhile, and a machine with one core has only one of them.
    private static let limit = 4
    private final class Activity: @unchecked Sendable {
        let lock = NSLock()
        var active = 0
        var peak = 0
        var completed = 0

        func run() {
            lock.withLock {
                active += 1
                peak = max(peak, active)
            }
            Thread.sleep(forTimeInterval: 0.0001)
            lock.withLock {
                active -= 1
                completed += 1
            }
        }
    }

    /// Runs `body` as a caller on a thread of its own. A block for a global queue need not get a
    /// thread while the cooperative ones wait for it, and these tests wait for their callers.
    private func onOwnThread(
        group: DispatchGroup, qos: QualityOfService = .default, _ body: @escaping @Sendable () -> Void
    ) {
        group.enter()
        let thread = Thread {
            body()
            group.leave()
        }
        thread.qualityOfService = qos
        thread.start()
    }

    @Test("Helpers take the caller's QoS; background work always runs at utility")
    func helperQoS() {
        // A relocation's helpers take the caller's QoS.
        #expect(ScanPool.Priority.foreground.helperQoS(caller: QOS_CLASS_USER_INITIATED) == .userInitiated)
        #expect(ScanPool.Priority.foreground.helperQoS(caller: QOS_CLASS_BACKGROUND) == .background)
        #expect(ScanPool.Priority.foreground.helperQoS(caller: QOS_CLASS_UTILITY) == .utility)
        #expect(ScanPool.Priority.foreground.helperQoS(caller: QOS_CLASS_UNSPECIFIED) == .default)
        // Background work runs at utility, never above or below it.
        #expect(ScanPool.Priority.background.helperQoS(caller: QOS_CLASS_USER_INITIATED) == .utility)
        #expect(ScanPool.Priority.background.helperQoS(caller: QOS_CLASS_BACKGROUND) == .utility)
    }

    @Test(
        "A relocation's helpers run at the caller's QoS",
        arguments: [DispatchQoS.QoSClass.userInitiated, .background]
    )
    func helpersRunAtTheCallersQoS(_ callerQoS: DispatchQoS.QoSClass) {
        let pool = ScanPool.Workers(limit: Self.limit)
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var helperClasses: [UInt32] = []
        }
        let seen = Seen()
        let done = DispatchGroup()
        onOwnThread(group: done, qos: callerQoS == .userInitiated ? .userInitiated : .background) {
            var callerID: UInt64 = 0
            pthread_threadid_np(nil, &callerID)
            let caller = callerID
            // Each file takes long enough that helpers start before the caller has taken every chunk.
            ScanPool.perform(iterations: 128 * 32, workers: pool) { _ in
                var threadID: UInt64 = 0
                pthread_threadid_np(nil, &threadID)
                if threadID != caller {
                    let qos = qos_class_self()
                    seen.lock.withLock { seen.helperClasses.append(qos.rawValue) }
                }
                Thread.sleep(forTimeInterval: 0.0001)
            }
        }
        done.wait()
        // Every chunk a helper ran, it ran at the caller's QoS. At background QoS macOS may not
        // start a helper before the caller has taken every chunk, so only user-initiated
        // callers must see one.
        if callerQoS == .userInitiated { #expect(!seen.helperClasses.isEmpty) }
        #expect(seen.helperClasses.allSatisfy { $0 == callerQoS.rawValue.rawValue })
    }

    @Test("Raising a running job replaces background helpers and raises the caller")
    func raisesRunningJob() {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var classes: [UInt32] = []
            var completed = 0
        }
        let seen = Seen()
        let priority = RelocationPriority(qos: .background)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchGroup()
        onOwnThread(group: done, qos: .background) {
            ScanPool.perform(
                iterations: 128 * 32, workers: ScanPool.Workers(limit: Self.limit), scheduling: priority
            ) { index in
                // Hold every initial chunk so no later chunk can be claimed before the raise.
                if index < 128 * Self.limit, index.isMultiple(of: 128) {
                    started.signal()
                    release.wait()
                }
                if index >= 128 * Self.limit, index.isMultiple(of: 128) {
                    let qos = qos_class_self().rawValue
                    seen.lock.withLock { seen.classes.append(qos) }
                }
                seen.lock.withLock { seen.completed += 1 }
                Thread.sleep(forTimeInterval: 0.00001)
            }
        }
        #expect(started.wait(timeout: .now() + 5) == .success)
        priority.raise(to: .userInitiated)
        for _ in 0..<Self.limit { release.signal() }
        done.wait()
        #expect(seen.completed == 128 * 32)
        #expect(seen.classes.count == 32 - Self.limit)
        #expect(seen.classes.allSatisfy { $0 == QOS_CLASS_USER_INITIATED.rawValue })
    }

    @Test("Lowering the cap lets current chunks drain before starting serial chunks")
    func lowersRunningCap() {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var active = 0
            var laterPeak = 0
            var completed = 0
        }
        let seen = Seen()
        let priority = RelocationPriority(qos: .userInitiated, maximumWorkers: Self.limit)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchGroup()
        onOwnThread(group: done, qos: .userInitiated) {
            ScanPool.perform(
                iterations: 128 * 16, workers: ScanPool.Workers(limit: Self.limit), scheduling: priority
            ) { index in
                if index.isMultiple(of: 128) {
                    seen.lock.withLock {
                        seen.active += 1
                        if index >= 128 * Self.limit { seen.laterPeak = max(seen.laterPeak, seen.active) }
                    }
                    if index < 128 * Self.limit {
                        started.signal()
                        release.wait()
                    }
                }
                Thread.sleep(forTimeInterval: 0.00001)
                seen.lock.withLock {
                    seen.completed += 1
                    if index % 128 == 127 { seen.active -= 1 }
                }
            }
        }
        for _ in 0..<Self.limit { #expect(started.wait(timeout: .now() + 5) == .success) }
        priority.maximumWorkers = 1
        for _ in 0..<Self.limit { release.signal() }
        done.wait()
        #expect(seen.completed == 128 * 16)
        #expect(seen.laterPeak == 1)
    }

    @Test("Queued background helpers cannot block replacements at raised QoS")
    func raisesBeforeHelpersStart() {
        final class Queued: @unchecked Sendable {
            let lock = NSLock()
            var background: [@Sendable () -> Void] = []
            var helperRan = false
            var completed = 0
        }
        let queued = Queued()
        let helperStarted = DispatchGroup()
        helperStarted.enter()
        let pool = ScanPool.Workers(limit: 2) { qos, body in
            if qos == .background {
                queued.lock.withLock { queued.background.append(body) }
            } else {
                let thread = Thread(block: body)
                thread.qualityOfService = .userInitiated
                thread.start()
            }
        }
        let priority = RelocationPriority(qos: .background)
        let done = DispatchGroup()
        onOwnThread(group: done, qos: .background) {
            var identifier: UInt64 = 0
            pthread_threadid_np(nil, &identifier)
            let caller = identifier
            ScanPool.perform(iterations: 128 * 4, workers: pool, scheduling: priority) { index in
                var current: UInt64 = 0
                pthread_threadid_np(nil, &current)
                if current != caller {
                    #expect(qos_class_self() == QOS_CLASS_USER_INITIATED)
                    queued.lock.withLock {
                        if !queued.helperRan {
                            queued.helperRan = true
                            helperStarted.leave()
                        }
                    }
                } else if index == 128 {
                    #expect(helperStarted.wait(timeout: .now() + 2) == .success)
                }
                queued.lock.withLock { queued.completed += 1 }
                if index == 0 { priority.raise(to: .userInitiated) }
            }
        }
        done.wait()
        #expect(queued.helperRan)
        #expect(queued.completed == 128 * 4)
        // None of the stale blocks has started. Run them after closure too: they must do no work.
        let stale = queued.lock.withLock { queued.background }
        #expect(stale.count == 1)
        for body in stale { body() }
        #expect(queued.completed == 128 * 4)
    }

    @Test("A caller waiting for its cap leaves shared places for another job")
    func cappedCallerLeavesSharedPlace() {
        let pool = ScanPool.Workers(limit: 2)
        let priority = RelocationPriority(qos: .userInitiated, maximumWorkers: 2)
        let callerStarted = DispatchSemaphore(value: 0)
        let helperStarted = DispatchSemaphore(value: 0)
        let releaseCaller = DispatchSemaphore(value: 0)
        let releaseHelper = DispatchSemaphore(value: 0)
        let callerFinishedChunk = DispatchSemaphore(value: 0)
        let done = DispatchGroup()
        onOwnThread(group: done, qos: .userInitiated) {
            var identifier: UInt64 = 0
            pthread_threadid_np(nil, &identifier)
            let caller = identifier
            ScanPool.perform(iterations: 128 * 4, workers: pool, scheduling: priority) { index in
                var current: UInt64 = 0
                pthread_threadid_np(nil, &current)
                if index.isMultiple(of: 128) {
                    if current == caller {
                        callerStarted.signal()
                        releaseCaller.wait()
                    } else {
                        helperStarted.signal()
                        releaseHelper.wait()
                    }
                }
                if current == caller, index % 128 == 127 { callerFinishedChunk.signal() }
            }
        }
        #expect(callerStarted.wait(timeout: .now() + 5) == .success)
        #expect(helperStarted.wait(timeout: .now() + 5) == .success)
        priority.maximumWorkers = 1
        releaseCaller.signal()
        #expect(callerFinishedChunk.wait(timeout: .now() + 5) == .success)
        // Keep the helper's chunk open while the caller reaches its next capacity check.
        Thread.sleep(forTimeInterval: 0.1)
        let other = DispatchGroup()
        onOwnThread(group: other) { ScanPool.perform(iterations: 1, workers: pool) { _ in } }
        #expect(other.wait(timeout: .now() + 2) == .success)
        // Release all remaining chunks even if an expectation above failed.
        for _ in 0..<4 {
            releaseCaller.signal()
            releaseHelper.signal()
        }
        done.wait()
        other.wait()
    }

    @Test("Priority only rises and a finished handle ignores changes")
    func priorityOnlyRises() {
        let priority = RelocationPriority(qos: .userInitiated, maximumWorkers: 2)
        priority.raise(to: .background)
        priority.raise(to: .userInitiated)
        #expect(priority.qos == .userInitiated)
        priority.maximumWorkers = 0
        #expect(priority.maximumWorkers == 1)
        priority.finish()
        priority.raise(to: .userInteractive)
        priority.maximumWorkers = 4
        #expect(priority.qos == .userInitiated)
        #expect(priority.maximumWorkers == 1)
    }

    @Test("Callers on Swift's cooperative threads, more of them than there are cores, all complete")
    func cooperativeCallers() async {
        let activity = Activity()
        let callers = ProcessInfo.processInfo.activeProcessorCount * 2
        // A caller waits for a place only while a worker that has begun holds it, never for a
        // helper that has yet to start, so blocking every cooperative thread cannot stop them.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<callers {
                group.addTask { ScanPool.perform(iterations: 1024) { _ in activity.run() } }
            }
        }
        #expect(activity.completed == callers * 1024)
        #expect(activity.peak <= ScanPool.workerCount)
    }

    @Test("Concurrent trees share one worker limit and complete every file")
    func sharedLimit() {
        let pool = ScanPool.Workers(limit: Self.limit)
        let activity = Activity()
        DispatchQueue.concurrentPerform(iterations: 3) { _ in
            ScanPool.perform(iterations: 1024, workers: pool) { _ in activity.run() }
        }
        #expect(activity.completed == 3072)
        #expect(activity.peak > 0)
        #expect(activity.peak <= Self.limit)
    }

    @Test("Work started from a worker and from many busy callers completes")
    func nestedAndCrowded() {
        let pool = ScanPool.Workers(limit: Self.limit)
        let activity = Activity()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            ScanPool.perform(iterations: 4, workers: pool) { _ in
                ScanPool.perform(iterations: 256, workers: pool) { _ in activity.run() }
            }
        }
        #expect(activity.completed == 64 * 4 * 256)
        #expect(activity.peak <= Self.limit)
    }

    @Test("Background work waits while a foreground job is open")
    func backgroundYields() {
        let pool = ScanPool.Workers(limit: Self.limit)
        let activity = Activity()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let foreground = DispatchGroup()
        onOwnThread(group: foreground) {
            ScanPool.perform(iterations: 1, workers: pool) { _ in
                started.signal()
                release.wait()
            }
        }
        started.wait()
        let background = DispatchGroup()
        onOwnThread(group: background) {
            ScanPool.perform(iterations: 1024, priority: .background, workers: pool) { _ in activity.run() }
        }
        // The foreground job holds one place and leaves the others free, but they stay unused.
        #expect(background.wait(timeout: .now() + 0.3) == .timedOut)
        #expect(activity.lock.withLock { activity.completed } == 0)
        release.signal()
        foreground.wait()
        background.wait()
        #expect(activity.completed == 1024)
    }

    @Test("Background helpers rejoin once foreground work is over")
    func backgroundRejoins() {
        let pool = ScanPool.Workers(limit: Self.limit)
        let activity = Activity()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let foreground = DispatchGroup()
        onOwnThread(group: foreground) {
            ScanPool.perform(iterations: 1, workers: pool) { _ in
                started.signal()
                release.wait()
            }
        }
        started.wait()
        let background = DispatchGroup()
        onOwnThread(group: background) {
            ScanPool.perform(iterations: 2048, priority: .background, workers: pool) { _ in
                // The first files hold on until a second worker is busy too; a serial scan never has one.
                activity.lock.withLock {
                    activity.active += 1
                    activity.peak = max(activity.peak, activity.active)
                }
                let deadline = Date().addingTimeInterval(1)
                while activity.lock.withLock({ activity.peak < 2 && activity.completed == 0 }), Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.001)
                }
                activity.lock.withLock {
                    activity.active -= 1
                    activity.completed += 1
                }
            }
        }
        // Give the helpers time to find the foreground job open.
        Thread.sleep(forTimeInterval: 0.2)
        release.signal()
        foreground.wait()
        background.wait()
        #expect(activity.completed == 2048)
        #expect(activity.peak >= 2)
    }

    @Test("Foreground helpers wait for the places background work still holds")
    func foregroundGetsHeldPlaces() {
        let pool = ScanPool.Workers(limit: Self.limit)
        let holding = Activity()
        let gate = NSLock()
        gate.lock()
        let background = DispatchGroup()
        onOwnThread(group: background) {
            // One chunk per worker, each held at its first file until the gate opens.
            ScanPool.perform(iterations: Self.limit * 128, priority: .background, workers: pool) { index in
                guard index.isMultiple(of: 128) else { return }
                holding.lock.withLock { holding.active += 1 }
                gate.lock()
                gate.unlock()
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while holding.lock.withLock({ holding.active }) < Self.limit, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        let activity = Activity()
        let foreground = DispatchGroup()
        onOwnThread(group: foreground) {
            ScanPool.perform(iterations: 1024, workers: pool) { _ in
                // The first files hold on until a second worker is busy too; a serial pass never has one.
                activity.lock.withLock {
                    activity.active += 1
                    activity.peak = max(activity.peak, activity.active)
                }
                let deadline = Date().addingTimeInterval(1)
                while activity.lock.withLock({ activity.peak < 2 && activity.completed == 0 }), Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.001)
                }
                activity.lock.withLock {
                    activity.active -= 1
                    activity.completed += 1
                }
            }
        }
        // Give the foreground helpers time to find every place taken.
        Thread.sleep(forTimeInterval: 0.2)
        gate.unlock()
        background.wait()
        foreground.wait()
        #expect(activity.completed == 1024)
        #expect(activity.peak >= 2)
    }

    @Test("Foreground and background jobs together share the limit and complete")
    func mixedPriorities() {
        let pool = ScanPool.Workers(limit: Self.limit)
        let activity = Activity()
        DispatchQueue.concurrentPerform(iterations: 6) { job in
            let priority: ScanPool.Priority = job.isMultiple(of: 2) ? .background : .foreground
            ScanPool.perform(iterations: 512, priority: priority, workers: pool) { _ in
                activity.run()
            }
        }
        #expect(activity.completed == 6 * 512)
        #expect(activity.peak <= Self.limit)
    }

    /// The threads working for a relocation at a time, each counted once however deep it is in.
    private final class Threads: @unchecked Sendable {
        let lock = NSLock()
        var depth: [UInt64: Int] = [:]
        var peak = 0
        var completed = 0

        func working<Result>(_ body: () throws -> Result) rethrows -> Result {
            var identifier: UInt64 = 0
            pthread_threadid_np(nil, &identifier)
            lock.withLock {
                depth[identifier, default: 0] += 1
                peak = max(peak, depth.count)
            }
            defer {
                lock.withLock {
                    depth[identifier, default: 1] -= 1
                    if depth[identifier] == 0 { depth[identifier] = nil }
                }
            }
            return try body()
        }
    }

    @Test("Build folders signed at once stay within the cap of their relocation, scans included")
    func foldersShareCap() throws {
        let threads = Threads()
        let pool = ScanPool.Workers(limit: Self.limit)
        let priority = RelocationPriority(qos: .userInitiated, maximumWorkers: 2)
        let folders = (0..<4).map { "folder \($0)" }
        let names = try Relocation.eachAtOnce(folders, priority: priority) { folder in
            threads.working {
                // Work of the step itself, then a scan whose helpers need places of their own.
                Thread.sleep(forTimeInterval: 0.001)
                ScanPool.perform(iterations: 128 * 8, workers: pool, scheduling: priority) { _ in
                    threads.working {
                        Thread.sleep(forTimeInterval: 0.00001)
                        threads.lock.withLock { threads.completed += 1 }
                    }
                }
                return folder
            }
        }
        #expect(names == folders)
        #expect(threads.completed == 4 * 128 * 8)
        #expect(threads.peak <= 2)
    }

    @Test("Build folders are signed at once without a cap, and under one that allows it")
    func foldersRunTogether() throws {
        for priority in [nil, RelocationPriority(maximumWorkers: 2)] {
            let started = DispatchGroup()
            for _ in 0..<2 { started.enter() }
            let met = try Relocation.eachAtOnce(["a", "b"], priority: priority) { _ in
                started.leave()
                return started.wait(timeout: .now() + 5) == .success
            }
            #expect(met == [true, true])
        }
    }

    @Test("A cap raised while folders are signed lets the waiting ones start")
    func raisedCapLetsFoldersIn() {
        let priority = RelocationPriority(maximumWorkers: 1)
        let first = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        final class Order: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
        }
        let order = Order()
        let done = DispatchGroup()
        onOwnThread(group: done) {
            _ = try? Relocation.eachAtOnce(["a", "b"], priority: priority) { _ in
                let position = order.lock.withLock {
                    order.count += 1
                    return order.count
                }
                if position == 1 {
                    first.signal()
                    _ = finish.wait(timeout: .now() + 5)
                } else {
                    second.signal()
                }
            }
        }
        #expect(first.wait(timeout: .now() + 5) == .success)
        // The first folder holds the only place.
        #expect(second.wait(timeout: .now() + 0.2) == .timedOut)
        priority.maximumWorkers = 2
        #expect(second.wait(timeout: .now() + 5) == .success)
        finish.signal()
        done.wait()
    }
}
