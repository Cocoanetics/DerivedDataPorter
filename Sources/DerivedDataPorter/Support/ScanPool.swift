import Foundation

/// All relocations in a host process share these utility workers. Chunking keeps a large tree
/// from creating one operation per file, while leaving cores available to compilers.
enum ScanPool {
    static let workerCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "DerivedDataPorter.scan"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = workerCount
        return queue
    }()

    static func perform(iterations: Int, body: @escaping @Sendable (Int) -> Void) {
        let operations = stride(from: 0, to: iterations, by: 128).map { start in
            BlockOperation {
                for index in start..<min(start + 128, iterations) { body(index) }
            }
        }
        queue.addOperations(operations, waitUntilFinished: true)
    }
}
