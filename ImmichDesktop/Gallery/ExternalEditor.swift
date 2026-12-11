import AppKit
import UniformTypeIdentifiers

/// Edit in another app, like Photos' Edit With: the original is downloaded to a
/// private folder and opened in the chosen app. Once the user has saved there,
/// the file is uploaded as a new Asset that takes the original's albums, favorite
/// and shared links and is stacked on top of it, so the original stays untouched.
@MainActor
@Observable
final class ExternalEditor {
    struct Session {
        enum State: Equatable { case downloading, editing, saving, failed(String) }
        let asset: ImmichAsset
        let appName: String
        var file: URL?
        var openedModification: Date?
        var changed = false
        var state: State
    }

    private(set) var sessions: [String: Session] = [:]
    private var activation: NSObjectProtocol?

    init() {
        Self.removeLeftovers()
        activation = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkForChanges() }
        }
    }

    func session(for assetID: String) -> Session? { sessions[assetID] }

    /// Apps that can open the Asset's file type, the default one first.
    static func editors(for asset: ImmichAsset) -> [URL] {
        let ext = (asset.originalFileName as NSString).pathExtension
        guard let type = UTType(filenameExtension: ext) else { return [] }
        let own = Bundle.main.bundleURL.standardizedFileURL
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: type)
            .filter { $0.standardizedFileURL != own }
        if let preferred = NSWorkspace.shared.urlForApplication(toOpen: type),
           let i = apps.firstIndex(of: preferred) {
            apps.insert(apps.remove(at: i), at: 0)
        }
        return apps
    }

    static func displayName(of app: URL) -> String {
        FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    func open(_ asset: ImmichAsset, in app: URL, client: ImmichClient) {
        guard sessions[asset.id] == nil || sessions[asset.id]?.state != .saving else { return }
        discardFiles(for: asset.id)
        sessions[asset.id] = Session(asset: asset, appName: Self.displayName(of: app), state: .downloading)
        Task {
            do {
                let folder = Self.folder(for: asset.id)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = try await client.downloadOriginal(
                    id: asset.id, to: folder.appendingPathComponent(Self.safeName(asset.originalFileName)))
                let modified = Self.modification(of: file)
                guard sessions[asset.id] != nil else { return discardFiles(for: asset.id) }
                sessions[asset.id]?.file = file
                sessions[asset.id]?.openedModification = modified
                sessions[asset.id]?.state = .editing
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration)
            } catch {
                sessions[asset.id]?.state = .failed("Couldn't open it in \(Self.displayName(of: app)). \(error.localizedDescription)")
            }
        }
    }

    /// Uploads the edited file and stacks it over the original. Returns the new Asset.
    func save(assetID: String, client: ImmichClient) async -> ImmichAsset? {
        checkForChanges()
        guard let session = sessions[assetID], let file = session.file, session.state != .saving else { return nil }
        guard session.changed else {
            sessions[assetID]?.state = .failed("Save your changes in \(session.appName) first, then come back.")
            return nil
        }
        sessions[assetID]?.state = .saving
        let original = session.asset
        do {
            let result = try await client.uploadFile(at: file, filename: original.originalFileName,
                                                     dateFallback: Self.captureDate(of: original))
            guard !result.alreadyExisted else {
                throw RequestRefused.rejected("Immich already has this exact file, so nothing was added.")
            }
            let edited = result.asset
            try await client.copyAssetMetadata(from: original.id, to: edited.id)
            if let text = original.exifInfo?.description, !text.isEmpty {
                try? await client.updateAsset(id: edited.id, description: text)
            }
            try await client.createStack(assetIDs: [edited.id, original.id])
            discard(assetID: assetID)
            return edited
        } catch {
            sessions[assetID]?.state = .failed("Couldn't save the edited copy. \(error.localizedDescription) It needs the API key's asset.upload, asset.copy and stack.create permissions.")
            return nil
        }
    }

    func discard(assetID: String) {
        sessions[assetID] = nil
        discardFiles(for: assetID)
    }

    func dismissError(assetID: String) {
        guard case .failed = sessions[assetID]?.state else { return }
        if sessions[assetID]?.file == nil { discard(assetID: assetID) } else { sessions[assetID]?.state = .editing }
    }

    func checkForChanges() {
        for (id, session) in sessions {
            guard let file = session.file, let opened = session.openedModification,
                  let now = Self.modification(of: file) else { continue }
            if now > opened && !session.changed { sessions[id]?.changed = true }
        }
    }

    // MARK: - Files

    /// Another app can only save into a folder it can reach, which an app's own
    /// container is not; Pictures is, through the pictures entitlement.
    private static var root: URL {
        let home = getpwuid(getuid()).flatMap { String(validatingUTF8: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Pictures/Immich Edits", isDirectory: true)
    }

    private static func folder(for assetID: String) -> URL {
        root.appendingPathComponent(assetID, isDirectory: true)
    }

    private func discardFiles(for assetID: String) {
        try? FileManager.default.removeItem(at: Self.folder(for: assetID))
        Self.removeRootIfEmpty()
    }

    /// Clears edits left by a previous gallery window; only the per-Asset folders
    /// this class makes are touched, and the shared folder goes once it is empty.
    private static func removeLeftovers() {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where UUID(uuidString: folder.lastPathComponent) != nil {
            try? fm.removeItem(at: folder)
        }
        removeRootIfEmpty()
    }

    private static func removeRootIfEmpty() {
        if (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.allSatisfy({ $0 == ".DS_Store" }) == true {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func safeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "photo" + cleaned : cleaned
    }

    private static func modification(of file: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    }

    private static func captureDate(of asset: ImmichAsset) -> Date? {
        guard let text = asset.exifInfo?.dateTimeOriginal ?? asset.fileCreatedAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
