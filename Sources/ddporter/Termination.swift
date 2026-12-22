import DerivedDataPorter
import Foundation

/// What SIGTERM does to a relocation: it asks the relocation to stop, stops the compilers it has
/// started, and the tool then exits with 143 (128 + SIGTERM), as a shell reports a process that
/// SIGTERM ended. Work that cannot be cancelled ends at once with that status.
final class Termination: @unchecked Sendable {
    static let exitCode: Int32 = 128 + SIGTERM

    private let lock = NSLock()
    private var requested = false
    private var cancellable = false
    private let source: DispatchSourceSignal

    init() {
        source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue(label: "ddporter.sigterm"))
        source.setEventHandler { [unowned self] in self.receive() }
        signal(SIGTERM, SIG_IGN)
        source.resume()
    }

    /// Whether SIGTERM came.
    var isRequested: Bool { lock.withLock { requested } }

    /// Runs work that asks `isRequested` and throws `CancellationError` once it is set.
    func cancellable<Result>(_ work: () throws -> Result) throws -> Result {
        let isLate = lock.withLock {
            cancellable = true
            return requested
        }
        if isLate { exit(Self.exitCode) }
        defer { lock.withLock { cancellable = false } }
        return try work()
    }

    private func receive() {
        let canWait = lock.withLock {
            requested = true
            return cancellable
        }
        ChildProcesses.terminateAll()
        if !canWait { exit(Self.exitCode) }
    }
}
