import Foundation

/// Mutable scheduling for one relocation. Keep this handle to raise its QoS or change its
/// worker cap from another thread. Changes apply before new chunks; work already begun finishes.
/// Omit the handle to keep the caller's QoS and the process-wide worker limit.
public final class RelocationPriority: @unchecked Sendable {
    private let lock = NSLock()
    private var current: DispatchQoS.QoSClass
    private var cap: Int?
    private var finished = false

    /// Defaults to the creating thread's QoS. A nil cap uses the shared worker limit;
    /// values below one are treated as one. The cap includes the calling thread.
    public init(qos: DispatchQoS.QoSClass? = nil, maximumWorkers: Int? = nil) {
        current = Self.normalized(qos ?? DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .default)
        cap = maximumWorkers.map { max(1, $0) }
    }

    public var qos: DispatchQoS.QoSClass { lock.withLock { current } }

    public var maximumWorkers: Int? {
        get { lock.withLock { cap } }
        set { lock.withLock { if !finished { cap = newValue.map { max(1, $0) } } } }
    }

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
