import Foundation
import OSLog
import UniformTypeIdentifiers

let shareLog = Logger(subsystem: "org.kartax.ImmichDesktop", category: "share")

@MainActor
final class ShareModel: ObservableObject {
    enum Phase: Equatable {
        case notConfigured
        case loading
        case ready
        case uploading(done: Int, total: Int)
        case finished
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var itemCount = 0
    @Published private(set) var albums: [ImmichAlbum] = []
    @Published var albumID: String?
    @Published private(set) var uploaded = 0
    @Published private(set) var existing = 0
    @Published private(set) var failures: [String] = []
    @Published private(set) var albumNote: String?

    private let providers: [NSItemProvider]
    private let finish: () -> Void
    private let cancel: () -> Void
    private let stagingDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShareExt-" + UUID().uuidString, isDirectory: true)
    private var staged: [URL] = []
    private var work: Task<Void, Never>?
    private var client: ImmichClient?

    init(providers: [NSItemProvider], finish: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.providers = providers
        self.finish = finish
        self.cancel = cancel
        itemCount = providers.count
        guard let client = ImmichClient() else {
            shareLog.error("Share: app not configured")
            phase = .notConfigured
            return
        }
        self.client = client
        work = Task { await prepare(client) }
    }

    private func prepare(_ client: ImmichClient) async {
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        // Providers hand over temp files that vanish when the callback returns, so
        // every item is copied into the extension's own temp dir before anything else.
        for provider in providers {
            if let url = try? await stage(provider) { staged.append(url) }
        }
        itemCount = staged.count
        shareLog.info("Share: staged \(self.staged.count, privacy: .public) of \(self.providers.count, privacy: .public) item(s)")
        if staged.isEmpty {
            failures = ["None of the shared items could be read."]
            phase = .finished
            return
        }
        phase = .ready
        albums = ((try? await client.albums()) ?? []).sorted {
            $0.albumName.localizedCaseInsensitiveCompare($1.albumName) == .orderedAscending
        }
    }

    private func stage(_ provider: NSItemProvider) async throws -> URL {
        let type = [UTType.image, .movie].first { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        guard let type else { throw CocoaError(.fileReadUnsupportedScheme) }
        let dir = stagingDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                    return
                }
                do {
                    let copy = dir.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func upload() {
        guard let client, phase == .ready else { return }
        let files = staged
        let album = albumID
        phase = .uploading(done: 0, total: files.count)
        work = Task {
            var ids: [String] = []
            for (index, file) in files.enumerated() {
                if Task.isCancelled { break }
                do {
                    let result = try await client.uploadFile(at: file)
                    ids.append(result.asset.id)
                    if result.alreadyExisted { existing += 1 } else { uploaded += 1 }
                } catch is CancellationError {
                    break
                } catch {
                    shareLog.error("Share upload failed for \(file.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    failures.append("\(file.lastPathComponent): \(error.localizedDescription)")
                }
                phase = .uploading(done: index + 1, total: files.count)
            }
            if let album, !ids.isEmpty, !Task.isCancelled {
                do { try await client.addAssets(ids: ids, toAlbum: album) }
                catch {
                    shareLog.error("Share album add failed: \(error.localizedDescription, privacy: .public)")
                    albumNote = "Uploaded, but adding to the album failed: \(error.localizedDescription)"
                }
            }
            phase = .finished
        }
    }

    func close() {
        let finished = phase == .finished || phase == .notConfigured
        work?.cancel()
        try? FileManager.default.removeItem(at: stagingDir)
        if finished { finish() } else { cancel() }
    }
}
