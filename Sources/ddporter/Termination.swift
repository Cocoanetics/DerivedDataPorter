import DerivedDataPorter
import Foundation

/// What SIGTERM does to a relocation: it asks the relocation to stop, stops the compilers it has
/// started, and the tool then exits with 143 (128 + SIGTERM), as a shell reports a process that
/// SIGTERM ended. Work that cannot be cancelled ends at once with that status. Once the work is
/// done, SIGTERM no longer ends the tool, so that the report of a finished relocation is printed
/// in full and the tool exits with the status of that report.
final class Termination: @unchecked Sendable {
    static let exitCode: Int32 = 128 + SIGTERM

    private enum Phase {
        /// SIGTERM ends the tool at once.
        case immediate
        /// SIGTERM is asked for with `isRequested`.
        case cancellable
        /// The work is done; SIGTERM is ignored.
        case finished
    }

    private let lock = NSLock()
    private var requested = false
    private var phase = Phase.immediate
    private let source: DispatchSourceSignal

    init() {
        source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue(label: "ddporter.sigterm"))
        source.setEventHandler { [unowned self] in self.receive() }
        signal(SIGTERM, SIG_IGN)
        source.resume()
    }

    /// Whether SIGTERM came.
    var isRequested: Bool { lock.withLock { requested } }

    /// Runs work that asks `isRequested` and throws `CancellationError` once it is set. Any error
    /// thrown after SIGTERM came is a `CancellationError` too. When the work returns, SIGTERM is
    /// ignored from then on.
    func cancellable<Result>(_ work: () throws -> Result) throws -> Result {
        let isLate = lock.withLock {
            phase = .cancellable
            return requested
        }
        if isLate { exit(Self.exitCode) }
        let result: Result
        do {
            result = try work()
        } catch {
            let wasRequested = lock.withLock {
                phase = .immediate
                return requested
            }
            throw wasRequested ? CancellationError() : error
        }
        lock.withLock { phase = .finished }
        return result
    }

    /// Ends the window in which SIGTERM ends the tool, for work that cannot be cancelled and is done.
    func finish() {
        lock.withLock { phase = .finished }
    }

    private func receive() {
        let current = lock.withLock {
            requested = true
            return phase
        }
        switch current {
        case .immediate:
            ChildProcesses.terminateAll()
            exit(Self.exitCode)
        case .cancellable:
            ChildProcesses.terminateAll()
        case .finished:
            break
        }
    }
}
