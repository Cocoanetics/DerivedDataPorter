import Foundation

/// Mutable scheduling for one relocation. Keep this handle to raise its QoS or change its
/// worker cap from another thread. Changes apply before new chunks; work already begun finishes.
/// Omit the handle to keep the caller's QoS and the process-wide worker limit.
///
/// The cap holds for the whole relocation: for the chunks of all its scans together, and for the
/// steps it runs at once, such as signing several build folders.
public final class RelocationPriority: @unchecked Sendable {
    private let lock = NSCondition()
    private var current: DispatchQoS.QoSClass
    private var cap: Int?
    private var finished = false
    /// Threads of this relocation that hold a place: running a chunk of a scan, or a step that
    /// runs beside others.
    private var working = 0
    private static let placeKey = "DerivedDataPorter.RelocationPriority.place"

    /// Defaults to the creating thread's QoS. A nil cap uses the shared worker limit;
    /// values below one are treated as one. The cap includes the calling thread.
    public init(qos: DispatchQoS.QoSClass? = nil, maximumWorkers: Int? = nil) {
        current = Self.normalized(qos ?? DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .default)
        cap = maximumWorkers.map { max(1, $0) }
    }

    public var qos: DispatchQoS.QoSClass { lock.withLock { current } }

    public var maximumWorkers: Int? {
        get { lock.withLock { cap } }
        set {
            lock.withLock {
                if !finished { cap = newValue.map { max(1, $0) } }
                // A raised cap lets waiting threads in.
                lock.broadcast()
            }
        }
    }

    /// How the calling thread came to work for this relocation.
    enum Place {
        /// It took a place, which it gives back with `leave()`.
        case taken
        /// It holds one already, inside `withPlace`, and works on that.
        case held
        /// The cap is reached.
        case refused
    }

    /// Takes a place for the calling thread without waiting, unless it holds one already.
    func enter() -> Place {
        guard !holdsPlace else { return .held }
        return lock.withLock {
            guard working < cap ?? .max else { return .refused }
            working += 1
            return .taken
        }
    }

    func leave() {
        lock.withLock {
            working -= 1
            lock.broadcast()
        }
    }

    /// Waits until a place is free, or returns at once if the calling thread holds one. The place
    /// is not taken: `enter()` may still be refused if another thread came first.
    func waitForPlace() {
        guard !holdsPlace else { return }
        lock.lock()
        while working >= cap ?? .max { lock.wait() }
        lock.unlock()
    }

    /// Runs `body` on a place of this relocation, waiting for one first. The scans `body` starts
    /// run their chunks on the calling thread on that place; their helpers need places of their own.
    func withPlace<Result>(_ body: () throws -> Result) rethrows -> Result {
        guard !holdsPlace else { return try body() }
        lock.lock()
        while working >= cap ?? .max { lock.wait() }
        working += 1
        lock.unlock()
        Thread.current.threadDictionary[Self.placeKey] = self
        defer {
            Thread.current.threadDictionary[Self.placeKey] = nil
            leave()
        }
        return try body()
    }

    private var holdsPlace: Bool { Thread.current.threadDictionary[Self.placeKey] as AnyObject? === self }

    /// Equal or lower priorities, and changes after `run` returns or throws, do nothing.
    public func raise(to qos: DispatchQoS.QoSClass) {
        lock.withLock {
            let raised = Self.normalized(qos)
            if !finished, raised.rawValue.rawValue > current.rawValue.rawValue { current = raised }
        }
    }

    func finish() { lock.withLock { finished = true } }

    /// Only the calling thread changes its own QoS; dispatch helpers leave and are replaced.
    func applyToCaller() {
        let requested = qos.rawValue
        if qos_class_self().rawValue < requested.rawValue { pthread_set_qos_class_self_np(requested, 0) }
    }

    private static func normalized(_ qos: DispatchQoS.QoSClass) -> DispatchQoS.QoSClass {
        qos == .unspecified ? .default : qos
    }
}
