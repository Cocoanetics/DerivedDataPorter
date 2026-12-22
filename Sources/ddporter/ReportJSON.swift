import DerivedDataPorter
import Foundation

/// What `relocate --json` prints: the report, with the durations in seconds.
struct ReportJSON: Encodable {
    struct Step: Encodable {
        let step: String
        let duration: TimeInterval
    }

    let version = PorterVersion.current
    let isComplete: Bool
    let leftovers: [String]
    let totalDuration: TimeInterval
    let cloneDuration: TimeInterval
    let patchDuration: TimeInterval
    let steps: [Step]
    let scannedBytes: Int
    let patchedFiles: Int
    let indexedFiles: Int
    let recordedFiles: Int
    let recomputedSignatures: Int
    let notes: [String]
    let summary: String

    init(_ report: Relocation.Report) {
        isComplete = report.isComplete
        leftovers = report.leftovers
        totalDuration = report.totalDuration
        cloneDuration = report.cloneDuration
        patchDuration = report.patchDuration
        steps = report.stepDurations.map { Step(step: $0.step, duration: $0.duration) }
        scannedBytes = report.scannedBytes
        patchedFiles = report.patchedFiles
        indexedFiles = report.indexedFiles
        recordedFiles = report.recordedFiles
        recomputedSignatures = report.recomputedSignatures
        notes = report.notes
        summary = report.summary
    }

    /// What `relocate --prepare-index-only --json` prints: the same keys, with nothing relocated.
    init(preparedIndexIn duration: TimeInterval) {
        isComplete = true
        leftovers = []
        totalDuration = duration
        cloneDuration = 0
        patchDuration = 0
        steps = []
        scannedBytes = 0
        patchedFiles = 0
        indexedFiles = 0
        recordedFiles = 0
        recomputedSignatures = 0
        notes = []
        summary = "scan index written"
    }
}

/// Writes `relocate --progress-json` lines to standard error: `{"done":3,"step":"files","total":9}`,
/// with no `total` for a step that only begins.
final class ProgressLines: @unchecked Sendable {
    private struct Line: Encodable {
        let step: String
        let done: Int
        let total: Int?
    }

    private let isEnabled: Bool
    private let lock = NSLock()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    init(isEnabled: Bool) { self.isEnabled = isEnabled }

    func write(step: String, completed: Int, total: Int?) {
        guard isEnabled else { return }
        lock.withLock {
            guard var line = try? encoder.encode(Line(step: step, done: completed, total: total)) else { return }
            line.append(UInt8(ascii: "\n"))
            FileHandle.standardError.write(line)
        }
    }
}
