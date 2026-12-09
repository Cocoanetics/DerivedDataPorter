import Foundation

/// Lists shapes with their areas.
struct Report {
    let shapes: [Shape]
    let total: Double

    var text: String {
        let lines = shapes.map { $0.summary() }
        return (lines + [String(format: "total %.2f", total)]).joined(separator: "\n")
    }
}
