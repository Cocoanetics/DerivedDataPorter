import Foundation

/// The tasks of one build description, as far as their signatures need them.
struct TaskStore: Sendable {
    struct Task: Sendable {
        /// What the task does and to which files, as the build system names it.
        let ruleInfo: [String]
        /// The rule info joined by spaces; equals the `description` of the llbuild command.
        let description: String
        let arguments: [[UInt8]]
        let environment: [(key: [UInt8], value: [UInt8])]
        let additionalSignatureData: [UInt8]
        /// The serialized task action without its type code, if the task has one.
        let action: PackNode?
    }

    let data: [UInt8]
    let tasks: [Task]
    let byDescription: [String: [Int]]

    init(contentsOf path: String) throws {
        data = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
        let root = try PackNode.decode(data)
        var tasks: [Task] = []
        var byDescription: [String: [Int]] = [:]
        for node in root.elements {
            let fields = node.elements
            guard fields.count == 25 else { throw PorterError("Unexpected task layout (\(fields.count) fields)") }
            let ruleInfo = fields[4].elements.compactMap { $0.bytes.map { String(decoding: $0, as: UTF8.self) } }
            let description = ruleInfo.joined(separator: " ")
            let arguments = fields[6].elements.compactMap { $0.elements.last?.bytes }
            let environment = fields[8].elements
            let keys = environment.first?.elements.compactMap(\.bytes) ?? []
            let values = environment.last?.elements.compactMap(\.bytes) ?? []
            let action = fields[12].elements.count == 2 ? fields[12].elements[1] : nil
            byDescription[description, default: []].append(tasks.count)
            tasks.append(
                Task(
                    ruleInfo: ruleInfo, description: description, arguments: arguments,
                    environment: zip(keys, values).map { (key: $0, value: $1) },
                    additionalSignatureData: fields[5].bytes ?? [], action: action))
        }
        self.tasks = tasks
        self.byDescription = byDescription
    }

    /// The 32-character hash of the action's own serialization, stored as the innermost aggregate of one.
    static func storedActionHash(in node: PackNode) -> PackNode? {
        let elements = node.elements
        if elements.count == 1, let bytes = elements[0].bytes, bytes.count == 32 { return elements[0] }
        for element in elements.reversed() {
            if let found = storedActionHash(in: element) { return found }
        }
        return nil
    }
}
