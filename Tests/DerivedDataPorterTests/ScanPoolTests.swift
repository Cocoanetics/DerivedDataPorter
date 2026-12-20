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
}
