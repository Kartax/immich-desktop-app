import Foundation

/// Remembers which camera files were already handed to the Immich upload, so the
/// Import window can hide them and "Select New" works across launches. A file is
/// identified by device + name + size + creation time, because camera file names
/// repeat (IMG_0001 wraps) and a card or phone has no stable per-file ID.
struct ImportLedger {
    private struct Stored: Codable {
        var version: Int
        var keys: [String]
    }

    private(set) var keys: Set<String>
    private let fileURL: URL?

    /// Pass nil for an in-memory ledger. A missing or unreadable file starts empty.
    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            keys = Set(stored.keys)
        } else {
            keys = []
        }
    }

    static var defaultFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ImmichDesktop", isDirectory: true)
            .appendingPathComponent("ImportedDeviceFiles.json")
    }

    static func key(deviceID: String, name: String, size: Int64, created: Date?) -> String {
        let seconds = created.map { String(Int64($0.timeIntervalSince1970.rounded(.down))) } ?? "-"
        return [deviceID, name, String(size), seconds].joined(separator: "|")
    }

    func contains(_ key: String) -> Bool { keys.contains(key) }

    /// Inserts and persists atomically. The in-memory set is updated even if the write fails.
    mutating func insert(_ newKeys: some Sequence<String>) throws {
        let before = keys.count
        keys.formUnion(newKeys)
        guard keys.count != before, let fileURL else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Stored(version: 1, keys: keys.sorted()))
        try data.write(to: fileURL, options: .atomic)
    }
}

/// Splits files into download-then-upload chunks that bound temporary disk use and
/// never put two files with the same name in one chunk (uploads are matched back to
/// files by name).
enum ImportChunker {
    struct Item: Equatable {
        let name: String
        let size: Int64
    }

    static func chunks(of items: [Item], maxCount: Int = 40,
                       maxBytes: Int64 = 1 << 30) -> [[Int]] {
        var result: [[Int]] = []
        var current: [Int] = []
        var names = Set<String>()
        var bytes: Int64 = 0
        for (index, item) in items.enumerated() {
            let overflows = !current.isEmpty
                && (current.count >= maxCount || bytes + item.size > maxBytes || names.contains(item.name))
            if overflows {
                result.append(current)
                current = []; names = []; bytes = 0
            }
            current.append(index)
            names.insert(item.name)
            bytes += item.size
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
