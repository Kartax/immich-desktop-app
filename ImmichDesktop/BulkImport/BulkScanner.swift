import Foundation
import UniformTypeIdentifiers

/// One media file found by a scan; paths are relative to the scanned root.
struct ScannedFile: Equatable, Codable {
    let path: String
    let size: Int64
    /// Relative path of the matched Takeout sidecar.
    let sidecar: String?
    /// Immich album the file belongs to, from a Takeout album folder.
    let album: String?
}

struct ScanResult: Equatable {
    var files: [ScannedFile] = []
    var imageCount = 0
    var videoCount = 0
    var totalBytes: Int64 = 0
    var albums: [String: Int] = [:]
    var withMetadataCount: Int { files.reduce(0) { $0 + ($1.sidecar == nil ? 0 : 1) } }

    var fileCount: Int { files.count }
}

enum BulkScanner {
    enum Kind { case image, video }

    // Same extension lists as `ImmichClient.uploadFile`, which rejects anything else.
    private static let extraImages: Set<String> = ["3fr", "ari", "arw", "bay", "cap", "cr2", "cr3", "crw", "dcr", "dcs", "dng", "drf", "eip", "erf", "fff", "iiq", "jxl", "k25", "kdc", "mdc", "mef", "mos", "mrw", "nef", "nrw", "obm", "orf", "pef", "ptx", "pxn", "r3d", "raf", "raw", "rw2", "rwl", "rwz", "sr2", "srf", "srw", "x3f", "mpo"]
    private static let extraVideos: Set<String> = ["3gp", "avi", "flv", "insv", "m2ts", "mts", "mxf", "ts", "vob", "webm", "wmv", "mkv"]

    /// Image or video by UTType conformance (plus the RAW/video extras Immich takes).
    static func kind(ofExtension ext: String) -> Kind? {
        let ext = ext.lowercased()
        if ext.isEmpty || ext == "json" { return nil }
        if extraImages.contains(ext) { return .image }
        if extraVideos.contains(ext) { return .video }
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) { return .video }
        return nil
    }

    /// Pure core of a scan: group entries by folder, match sidecars, assign albums.
    /// `readTitle` returns the raw title of the `metadata.json` in a folder, or nil.
    static func analyze(entries: [(path: String, size: Int64)],
                        readTitle: (_ folder: String) -> String?) -> ScanResult {
        var byFolder: [String: [(name: String, size: Int64)]] = [:]
        for entry in entries {
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
            guard let name = parts.last, !parts.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) else { continue }
            byFolder[parts.dropLast().joined(separator: "/"), default: []].append((String(name), entry.size))
        }

        var albumCache: [String: String?] = [:]
        func album(of folder: String) -> String? {
            if let cached = albumCache[folder] { return cached }
            let result: String?
            if let names = byFolder[folder], names.contains(where: { $0.name.lowercased() == "metadata.json" }) {
                let name = folder.split(separator: "/").last.map(String.init) ?? folder
                result = TakeoutAlbum.albumName(title: readTitle(folder), folderName: name)
            } else if let slash = folder.lastIndex(of: "/") {
                result = album(of: String(folder[..<slash]))
            } else if folder.isEmpty {
                result = nil
            } else {
                result = album(of: "")
            }
            albumCache[folder] = .some(result)
            return result
        }

        var result = ScanResult()
        for folder in byFolder.keys.sorted() {
            let names = byFolder[folder]!
            var jsonNames: [String: String] = [:]
            for item in names where item.name.lowercased().hasSuffix(".json") {
                jsonNames[item.name.lowercased()] = item.name
            }
            let prefix = folder.isEmpty ? "" : folder + "/"
            let folderAlbum = album(of: folder)
            for item in names.sorted(by: { $0.name < $1.name }) {
                guard let kind = kind(ofExtension: (item.name as NSString).pathExtension) else { continue }
                let sidecar = jsonNames.isEmpty ? nil : TakeoutSidecar.match(for: item.name, in: jsonNames)
                result.files.append(ScannedFile(path: prefix + item.name, size: item.size,
                                                sidecar: sidecar.map { prefix + $0 }, album: folderAlbum))
                result.totalBytes += item.size
                if kind == .image { result.imageCount += 1 } else { result.videoCount += 1 }
                if let folderAlbum { result.albums[folderAlbum, default: 0] += 1 }
            }
        }
        return result
    }

    /// Walks `root` recursively. Blocking: call from a background task. Hidden files and
    /// folders are skipped; packages are not entered as media.
    static func scan(root: URL, isCancelled: () -> Bool = { false },
                     progress: ((Int) -> Void)? = nil) throws -> ScanResult {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles]) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let rootPath = root.standardizedFileURL.path
        var entries: [(path: String, size: Int64)] = []
        for case let url as URL in walker {
            if entries.count % 512 == 0 {
                if isCancelled() { throw CancellationError() }
                progress?(entries.count)
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPath + "/") else { continue }
            entries.append((String(path.dropFirst(rootPath.count + 1)), Int64(values.fileSize ?? 0)))
        }
        progress?(entries.count)
        return analyze(entries: entries) { folder in
            let url = folder.isEmpty ? root.appendingPathComponent("metadata.json")
                : root.appendingPathComponent(folder).appendingPathComponent("metadata.json")
            return (try? Data(contentsOf: url)).flatMap(TakeoutAlbum.title(fromMetadata:))
        }
    }

    /// Reads one sidecar; nil when it is unreadable or not Takeout JSON.
    static func readMetadata(root: URL, sidecar: String) -> TakeoutMetadata? {
        (try? Data(contentsOf: root.appendingPathComponent(sidecar))).flatMap { TakeoutMetadata(json: $0) }
    }
}
