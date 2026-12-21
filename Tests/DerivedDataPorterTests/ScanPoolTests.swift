import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Shared scan workers")
struct ScanPoolTests {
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

    @Test("Concurrent trees share one worker limit and complete every file")
    func sharedLimit() {
        let activity = Activity()
        DispatchQueue.concurrentPerform(iterations: 3) { _ in
            ScanPool.perform(iterations: 1024) { _ in activity.run() }
        }
        #expect(activity.completed == 3072)
        #expect(activity.peak > 0)
        #expect(activity.peak <= ScanPool.workerCount)
    }

    @Test("Work started from a worker and from many busy callers completes")
    func nestedAndCrowded() {
        let activity = Activity()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            ScanPool.perform(iterations: 4) { _ in
                ScanPool.perform(iterations: 256) { _ in activity.run() }
            }
        }
        #expect(activity.completed == 64 * 4 * 256)
        #expect(activity.peak <= ScanPool.workerCount)
    }

    @Test("Background work waits while a foreground job is open")
    func backgroundYields() {
        let activity = Activity()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let foreground = DispatchGroup()
        DispatchQueue.global().async(group: foreground) {
            ScanPool.perform(iterations: 1) { _ in
                started.signal()
                release.wait()
            }
        }
        started.wait()
        let background = DispatchGroup()
        DispatchQueue.global().async(group: background) {
            ScanPool.perform(iterations: 1024, priority: .background) { _ in activity.run() }
        }
        // The foreground job holds one place and leaves the others free, but they stay unused.
        #expect(background.wait(timeout: .now() + 0.3) == .timedOut)
        #expect(activity.lock.withLock { activity.completed } == 0)
        release.signal()
        foreground.wait()
        background.wait()
        #expect(activity.completed == 1024)
    }

    @Test("Foreground and background jobs together share the limit and complete")
    func mixedPriorities() {
        let activity = Activity()
        DispatchQueue.concurrentPerform(iterations: 6) { job in
            ScanPool.perform(iterations: 512, priority: job.isMultiple(of: 2) ? .background : .foreground) { _ in
                activity.run()
            }
        }
        #expect(activity.completed == 6 * 512)
        #expect(activity.peak <= ScanPool.workerCount)
    }
}
