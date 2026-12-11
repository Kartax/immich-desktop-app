import Foundation
import Observation

/// Writes AI descriptions into Immich for selected Assets that have none. Each
/// Asset's description is read fresh from the server first, so text someone
/// wrote by hand is never replaced.
@MainActor
@Observable
final class CaptionBatch {
    struct Steps {
        /// The Asset's current description on the server, nil or empty when unset.
        var currentDescription: (String) async throws -> String?
        /// A display-size JPEG of the Asset (a video's poster frame for videos).
        var preview: (String) async throws -> Data
        var describe: (Data) async throws -> String
        var save: (_ assetID: String, _ description: String) async throws -> Void
    }

    struct Failure: Identifiable, Equatable {
        let id: String
        let fileName: String
        let message: String
    }

    private(set) var isRunning = false
    private(set) var completedCount = 0
    private(set) var totalCount = 0
    private(set) var describedCount = 0
    private(set) var skippedCount = 0
    private(set) var failures: [Failure] = []
    private(set) var wasCancelled = false
    private(set) var hasResult = false

    private let makeSteps: () -> Steps?
    private var task: Task<Void, Never>?

    /// `steps` is resolved when a batch starts, so a changed connection is used.
    init(steps: (() -> Steps?)? = nil) {
        makeSteps = steps ?? { CaptionBatch.liveSteps() }
    }

    @discardableResult
    func start(assets: [ImmichAsset]) -> Bool {
        guard !isRunning, task == nil, let steps = makeSteps() else { return false }
        var seen = Set<String>()
        let snapshot = assets.filter { seen.insert($0.id).inserted }
        guard !snapshot.isEmpty else { return false }

        completedCount = 0
        totalCount = snapshot.count
        describedCount = 0
        skippedCount = 0
        failures = []
        wasCancelled = false
        hasResult = false
        isRunning = true
        task = Task { [weak self] in
            await self?.run(snapshot, steps: steps)
        }
        return true
    }

    func cancel() {
        task?.cancel()
    }

    func waitForCompletion() async {
        await task?.value
    }

    func dismissResult() {
        guard !isRunning else { return }
        hasResult = false
        failures = []
    }

    var progressText: String {
        "Describing \(min(completedCount + 1, totalCount)) of \(totalCount)"
    }

    var summary: String {
        var parts: [String] = []
        if wasCancelled { parts.append("Stopped") }
        parts.append("Described \(describedCount) \(describedCount == 1 ? "Asset" : "Assets")")
        if skippedCount > 0 { parts.append("\(skippedCount) already had a description") }
        if !failures.isEmpty { parts.append("\(failures.count) failed") }
        return parts.joined(separator: " · ")
    }

    private func run(_ assets: [ImmichAsset], steps: Steps) async {
        defer {
            isRunning = false
            hasResult = true
            task = nil
        }
        for asset in assets {
            if Task.isCancelled { wasCancelled = true; return }
            do {
                // The list's copy may predate an edit, so ask the server.
                let existing = try await steps.currentDescription(asset.id)
                if Self.hasText(existing) {
                    skippedCount += 1
                } else {
                    let image = try await steps.preview(asset.id)
                    try Task.checkCancellation()
                    guard let text = Self.cleanCaption(try await steps.describe(image)) else {
                        throw CaptionError.empty
                    }
                    try Task.checkCancellation()
                    try await steps.save(asset.id, text)
                    describedCount += 1
                }
            } catch is CancellationError {
                wasCancelled = true
                return
            } catch {
                if Task.isCancelled { wasCancelled = true; return }
                failures.append(Failure(id: asset.id, fileName: asset.originalFileName,
                                        message: error.localizedDescription))
            }
            completedCount += 1
        }
    }

    static func hasText(_ description: String?) -> Bool {
        !(description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static let maxCaptionLength = 300

    /// Model replies sometimes come quoted, labelled or over long. Returns nil
    /// when nothing usable is left.
    static func cleanCaption(_ raw: String) -> String? {
        var text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for label in ["Description:", "Caption:"] where text.lowercased().hasPrefix(label.lowercased()) {
            text = String(text.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
        }
        let quotes: [(Character, Character)] = [("\"", "\""), ("\u{201C}", "\u{201D}"), ("'", "'")]
        for (open, close) in quotes where text.count >= 2 && text.first == open && text.last == close {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard text.count > maxCaptionLength else { return text.isEmpty ? nil : text }
        let head = text.prefix(maxCaptionLength)
        if let end = head.lastIndex(where: { ".!?".contains($0) }), head.distance(from: head.startIndex, to: end) > 40 {
            return String(head[...end])
        }
        let words = head.split(separator: " ").dropLast().joined(separator: " ")
        return (words.isEmpty ? String(head) : words) + "…"
    }

    private enum CaptionError: LocalizedError {
        case empty
        var errorDescription: String? { "The model returned no description." }
    }

    private static func liveSteps() -> Steps? {
        guard let client = ImmichClient(), let describe = OnDeviceCaptioner.describe else { return nil }
        return Steps(
            currentDescription: { try await client.asset(id: $0).exifInfo?.description },
            preview: { try await client.thumbnail(id: $0, size: .preview) },
            describe: describe,
            save: { try await client.updateAsset(id: $0, description: $1) })
    }
}
