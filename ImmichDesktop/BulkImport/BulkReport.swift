import Foundation

/// The end-of-import summary: counts plus every file that needs attention.
struct BulkReport: Equatable {
    struct Item: Equatable, Identifiable {
        let id: String
        let file: String
        let reason: String
    }

    var jobStarted: Date
    var sources: [String]
    var cancelled: Bool
    var newCount = 0
    var alreadyExistedCount = 0
    var failures: [Item] = []
    var skipped: [Item] = []
    var warnings: [Item] = []

    static func make(job: BulkImportJob, states: [String: BulkFileState]) -> BulkReport {
        var report = BulkReport(jobStarted: job.createdAt, sources: job.sources.map(\.path),
                                cancelled: job.status == .cancelled)
        for key in states.keys.sorted() {
            let state = states[key]!
            let file = displayName(key: key, job: job)
            if state.uploaded {
                if state.alreadyExisted { report.alreadyExistedCount += 1 } else { report.newCount += 1 }
            } else if let failure = state.failure {
                report.failures.append(Item(id: key, file: file, reason: failure))
            }
            if let reason = state.skipReason { report.skipped.append(Item(id: key, file: file, reason: reason)) }
            for (n, warning) in state.warnings.enumerated() {
                report.warnings.append(Item(id: key + "#\(n)", file: file, reason: warning))
            }
        }
        return report
    }

    private static func displayName(key: String, job: BulkImportJob) -> String {
        guard let bar = key.firstIndex(of: "|"), let index = Int(key[..<bar]), job.sources.indices.contains(index) else {
            return key
        }
        let path = String(key[key.index(after: bar)...])
        return job.sources[index].kind == .zip ? job.sources[index].name + " > " + path : path
    }

    /// Plain text for saving to a file.
    var text: String {
        var lines = ["Immich Desktop bulk import report",
                     "Started: \(jobStarted.formatted(date: .abbreviated, time: .standard))",
                     cancelled ? "Result: cancelled" : "Result: finished", "", "Sources:"]
        lines += sources.map { "  \($0)" }
        lines += ["",
                  "Uploaded: \(newCount)",
                  "Already in library: \(alreadyExistedCount)",
                  "Skipped: \(skipped.count)",
                  "Failed: \(failures.count)",
                  "Warnings: \(warnings.count)"]
        func section(_ title: String, _ items: [Item]) {
            guard !items.isEmpty else { return }
            lines += ["", "\(title) (\(items.count))"]
            lines += items.map { "  \($0.file): \($0.reason)" }
        }
        section("Failed files", failures)
        section("Skipped files", skipped)
        section("Warnings (the file was uploaded, a follow-up step did not apply)", warnings)
        return lines.joined(separator: "\n") + "\n"
    }
}
