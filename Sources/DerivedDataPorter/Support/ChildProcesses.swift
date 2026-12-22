import Foundation

/// The compilers and other tools a relocation has started and not yet waited for, so that a caller
/// that is told to stop can stop them as well instead of waiting for them to finish.
public final class ChildProcesses: @unchecked Sendable {
    static let shared = ChildProcesses()

    private let lock = NSLock()
    private var running: Set<pid_t> = []
    private var isTerminating = false

    /// Starts a process and keeps it on the list until `wait` is called for it. Returns false if
    /// it could not be started, or was not because the children are being ended.
    func start(_ process: Process) -> Bool {
        lock.withLock {
            guard !isTerminating, (try? process.run()) != nil else { return false }
            running.insert(process.processIdentifier)
            return true
        }
    }

    /// Waits for a process `start` started and takes it off the list.
    func wait(for process: Process) {
        process.waitUntilExit()
        _ = lock.withLock { running.remove(process.processIdentifier) }
    }

    /// Sends `signal` to every child that runs and starts no more, in this whole process, until
    /// `resume` is called. A relocation that then wants to start one fails at what it needed it for.
    /// Safe to call from any thread.
    public static func terminateAll(with signal: Int32 = SIGTERM) {
        let identifiers = shared.lock.withLock {
            shared.isTerminating = true
            return shared.running
        }
        for identifier in identifiers { kill(identifier, signal) }
    }

    /// Lets relocations start children again after `terminateAll`, once the relocations it was
    /// meant to stop have returned.
    public static func resume() {
        shared.lock.withLock { shared.isTerminating = false }
    }
}
