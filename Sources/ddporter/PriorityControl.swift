import DerivedDataPorter
import Foundation

/// `relocate --control-stdin`: changes a caller sends while the relocation runs.
enum PriorityControl {
    /// Reads standard input on a thread of its own until it ends, and applies each line.
    static func listen(changing priority: RelocationPriority) {
        let thread = Thread {
            while let line = readLine() { apply(line, to: priority) }
        }
        thread.name = "ddporter.control"
        thread.start()
    }

    /// `max-workers <n>` or `raise <qos>`; anything else is ignored.
    static func apply(_ line: String, to priority: RelocationPriority) {
        let words = line.split(separator: " ")
        guard words.count == 2 else { return }
        switch words[0] {
        case "max-workers":
            if let count = Int(words[1]) { priority.maximumWorkers = count }
        case "raise":
            if let qos = qosClasses[String(words[1])] { priority.raise(to: qos) }
        default:
            return
        }
    }

    private static let qosClasses: [String: DispatchQoS.QoSClass] = [
        "background": .background, "utility": .utility, "default": .default,
        "user-initiated": .userInitiated, "user-interactive": .userInteractive,
    ]
}
