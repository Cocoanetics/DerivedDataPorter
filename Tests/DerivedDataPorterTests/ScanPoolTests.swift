import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Shared scan workers")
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
        DispatchQueue.global(qos: callerQoS).async(group: done) {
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
        DispatchQueue.global().async(group: foreground) {
            ScanPool.perform(iterations: 1, workers: pool) { _ in
                started.signal()
                release.wait()
            }
        }
        started.wait()
        let background = DispatchGroup()
        DispatchQueue.global().async(group: background) {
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
        DispatchQueue.global().async(group: foreground) {
            ScanPool.perform(iterations: 1, workers: pool) { _ in
                started.signal()
                release.wait()
            }
        }
        started.wait()
        let background = DispatchGroup()
        DispatchQueue.global().async(group: background) {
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
        DispatchQueue.global().async(group: background) {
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
        DispatchQueue.global().async(group: foreground) {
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
}
