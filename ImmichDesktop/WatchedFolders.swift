import Foundation
import UniformTypeIdentifiers

/// A user-chosen folder whose new media is uploaded automatically.
struct WatchedFolder: Codable, Identifiable, Equatable {
    let id: UUID
    /// Display only; access always goes through `bookmark`.
    var path: String
    var bookmark: Data
    var isEnabled: Bool
    /// Files modified after this moment still need uploading. Advances only after
    /// a fully successful batch, so a failed or interrupted batch is retried on
    /// the next launch (the server dedupes anything that did get through).
    var watermark: Date

    var displayName: String { URL(fileURLWithPath: path).lastPathComponent }
}

/// App-only persistence for watched folders.
///
/// Kept out of `AppConfig` on purpose: security-scoped app-scope bookmarks are only
/// valid in the process that made them, so the File Provider extension can never use
/// them, and watermarks are rewritten after every batch. `AppConfig`'s JSON is a
/// read-modify-write file shared with the extension, which would invite races.
struct WatchedFolderStore {
    private struct Stored: Codable { var folders: [WatchedFolder] = [] }

    let fileURL: URL

    static var standard: WatchedFolderStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return WatchedFolderStore(fileURL: base
            .appendingPathComponent("ImmichDesktop", isDirectory: true)
            .appendingPathComponent("watched-folders.json"))
    }

    func load() -> [WatchedFolder] {
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return [] }
        return stored.folders
    }

    func save(_ folders: [WatchedFolder]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Stored(folders: folders))
        try data.write(to: fileURL, options: .atomic)
    }
}

struct FileSnapshot: Equatable {
    var size: Int64
    var modified: Date

    /// Nil unless `url` is a regular, non-package file.
    static func read(_ url: URL) -> FileSnapshot? {
        guard let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, values.isPackage != true,
              let size = values.fileSize, let modified = values.contentModificationDate
        else { return nil }
        return FileSnapshot(size: Int64(size), modified: modified)
    }
}

enum MediaFileFilter {
    /// Hidden files and non-image/non-video types never qualify. Audio-only files
    /// are excluded because Immich does not accept them.
    static func qualifies(filename: String) -> Bool {
        guard !filename.hasPrefix("."),
              let type = UTType(filenameExtension: (filename as NSString).pathExtension.lowercased())
        else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }
}

/// Top-level (non-recursive) enumeration of a watched folder.
enum FolderScanner {
    struct Candidate: Equatable {
        let url: URL
        let modified: Date
    }

    static func candidates(in folder: URL, modifiedAfter watermark: Date) -> [Candidate] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return entries.compactMap { url in
            guard MediaFileFilter.qualifies(filename: url.lastPathComponent),
                  let snapshot = FileSnapshot.read(url), snapshot.modified > watermark
            else { return nil }
            return Candidate(url: url, modified: snapshot.modified)
        }.sorted { $0.modified < $1.modified }
    }
}

/// Debounce state: a file is released only after its size and modification date
/// have stayed unchanged for `settle` seconds, so partial writes are never uploaded.
struct StabilityTracker {
    private struct Entry {
        var snapshot: FileSnapshot
        var since: Date
    }

    let settle: TimeInterval
    private var entries: [String: Entry] = [:]
    private var handled: [String: FileSnapshot] = [:]

    init(settle: TimeInterval = 2) { self.settle = settle }

    var pendingPaths: [String] { Array(entries.keys) }
    var isEmpty: Bool { entries.isEmpty }

    mutating func observe(_ path: String, snapshot: FileSnapshot, at now: Date) {
        if handled[path] == snapshot { return }
        if let entry = entries[path], entry.snapshot == snapshot { return }
        entries[path] = Entry(snapshot: snapshot, since: now)
    }

    /// File vanished or is no longer eligible.
    mutating func forget(_ path: String) { entries[path] = nil }

    /// Removes and returns the paths whose snapshot has been stable long enough.
    mutating func takeStable(at now: Date) -> [(path: String, snapshot: FileSnapshot)] {
        let ready = entries.filter { now.timeIntervalSince($0.value.since) >= settle }
        for key in ready.keys { entries[key] = nil }
        return ready.map { ($0.key, $0.value.snapshot) }.sorted { $0.path < $1.path }
    }

    /// Prevents the same unchanged file from being queued again (a later edit still is).
    mutating func markHandled(_ path: String, snapshot: FileSnapshot) { handled[path] = snapshot }
}

/// Which watermark each folder may advance to once a batch fully succeeds.
struct WatermarkLedger {
    private(set) var newest: [UUID: Date] = [:]

    mutating func record(folderID: UUID, modified: Date) {
        newest[folderID] = max(newest[folderID] ?? .distantPast, modified)
    }
}
