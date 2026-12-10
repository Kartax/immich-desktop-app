import Foundation

/// A persisted bulk import: what to import and how far it got. App-only; the journal
/// holds file paths and Immich asset IDs, never credentials or file contents.
struct BulkImportJob: Codable, Identifiable, Equatable {
    struct Source: Codable, Equatable {
        enum Kind: String, Codable { case folder, zip }
        var kind: Kind
        var path: String
        /// Security-scoped bookmark, so a resumed job regains access after a relaunch.
        var bookmark: Data?
        var name: String { (path as NSString).lastPathComponent }
    }
    enum Status: String, Codable { case active, finished, cancelled }

    var id: UUID
    var createdAt: Date
    var connectionID: String
    var sources: [Source]
    var skipTrashed: Bool
    var completedSources: [Int] = []
    /// Album title -> Immich album ID, for albums created or found by this job.
    var albumIDs: [String: String] = [:]
    var status: Status = .active
}

/// One line of a job's append-only journal. Appending keeps a 100k-file import O(1)
/// per chunk, where rewriting a single state file would be O(n).
struct BulkJournalEntry: Codable, Equatable {
    enum Step: String, Codable {
        case uploaded   // asset created or found on the server (a: asset ID, e: already existed)
        case failed     // m: reason
        case skipped    // m: reason
        case posted     // favorites, archive and album membership applied
        case metadata   // location/date/description checked
        case warning    // a follow-up step failed; m: reason
    }
    var k: String       // "<source index>|<relative path>"
    var s: Step
    var a: String?
    var e: Bool?
    var m: String?
}

/// Everything the journal knows about one file, folded from its entries.
struct BulkFileState: Equatable {
    var assetID: String?
    var alreadyExisted = false
    var uploaded = false
    var posted = false
    var metadataDone = false
    var skipReason: String?
    var failure: String?
    var warnings: [String] = []

    /// Nothing left to do for this file.
    var isSettled: Bool { skipReason != nil || (uploaded && posted && metadataDone) }
}

final class BulkJobStore {
    let root: URL
    private var handles: [UUID: FileHandle] = [:]

    init(root: URL = BulkJobStore.defaultRoot) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    static var defaultRoot: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("BulkImport", isDirectory: true)
    }

    private func directory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func jobURL(_ id: UUID) -> URL { directory(id).appendingPathComponent("job.json") }
    private func journalURL(_ id: UUID) -> URL { directory(id).appendingPathComponent("journal.jsonl") }

    func save(_ job: BulkImportJob) throws {
        try FileManager.default.createDirectory(at: directory(job.id), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(job).write(to: jobURL(job.id), options: .atomic)
    }

    /// Unfinished jobs first, newest first.
    func loadJobs() -> [BulkImportJob] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            (try? Data(contentsOf: folder.appendingPathComponent("job.json")))
                .flatMap { try? decoder.decode(BulkImportJob.self, from: $0) }
        }.sorted { ($0.status == .active ? 0 : 1, $1.createdAt) < ($1.status == .active ? 0 : 1, $0.createdAt) }
    }

    func append(_ entries: [BulkJournalEntry], to id: UUID) throws {
        guard !entries.isEmpty else { return }
        var data = Data()
        let encoder = JSONEncoder()
        for entry in entries {
            data.append(try encoder.encode(entry))
            data.append(0x0A)
        }
        let handle: FileHandle
        if let open = handles[id] {
            handle = open
        } else {
            try FileManager.default.createDirectory(at: directory(id), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: journalURL(id).path) {
                FileManager.default.createFile(atPath: journalURL(id).path, contents: nil)
            }
            handle = try FileHandle(forWritingTo: journalURL(id))
            handles[id] = handle
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    func closeJournal(_ id: UUID) {
        try? handles[id]?.close()
        handles[id] = nil
    }

    /// Folds the journal into per-file state. A half-written last line is ignored.
    func loadStates(for id: UUID) -> [String: BulkFileState] {
        guard let data = try? Data(contentsOf: journalURL(id)) else { return [:] }
        return Self.fold(data)
    }

    static func fold(_ data: Data) -> [String: BulkFileState] {
        var states: [String: BulkFileState] = [:]
        let decoder = JSONDecoder()
        for line in data.split(separator: 0x0A) {
            guard let entry = try? decoder.decode(BulkJournalEntry.self, from: Data(line)) else { continue }
            apply(entry, to: &states)
        }
        return states
    }

    static func apply(_ entry: BulkJournalEntry, to states: inout [String: BulkFileState]) {
        var state = states[entry.k] ?? BulkFileState()
        switch entry.s {
        case .uploaded:
            state.uploaded = true
            state.assetID = entry.a
            state.alreadyExisted = entry.e ?? false
            state.failure = nil
        case .failed: state.failure = entry.m
        case .skipped: state.skipReason = entry.m ?? "Skipped"
        case .posted: state.posted = true
        case .metadata: state.metadataDone = true
        case .warning: if let message = entry.m { state.warnings.append(message) }
        }
        states[entry.k] = state
    }

    func delete(_ id: UUID) {
        closeJournal(id)
        try? FileManager.default.removeItem(at: directory(id))
    }
}
