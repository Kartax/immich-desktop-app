import AppKit
import ImageCaptureCore
import Observation
import UniformTypeIdentifiers

/// One photo or video on a connected device.
@MainActor
@Observable
final class CameraEntry: Identifiable {
    enum ThumbnailState { case idle, queued, loading, done, failed }

    nonisolated let id: ObjectIdentifier
    let file: ICCameraFile
    let name: String
    let size: Int64
    let created: Date?
    let isVideo: Bool
    let key: String
    var isImported: Bool
    var isSelected = false
    var thumbnail: NSImage?
    @ObservationIgnored fileprivate var thumbnailState = ThumbnailState.idle

    init(file: ICCameraFile, deviceID: String, isImported: Bool) {
        id = ObjectIdentifier(file)
        self.file = file
        name = file.name ?? file.originalFilename ?? "Unnamed"
        size = Int64(file.fileSize)
        created = file.creationDate
        isVideo = file.uti.flatMap(UTType.init)?.conforms(to: .movie) ?? false
        key = ImportLedger.key(deviceID: deviceID, name: name, size: size, created: created)
        self.isImported = isImported
    }
}

/// Drives the Import window: browses ImageCaptureCore devices, lists the selected
/// device's media, and runs download → upload chunks through the app-owned UploadBatch.
@MainActor
@Observable
final class DeviceImportModel: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    enum DeviceState: Equatable {
        case none, opening, restricted, loading, ready
        case failed(String)
    }

    enum Phase: Equatable {
        case idle
        case downloading(done: Int, total: Int)
        case uploading
        case deleting
    }

    private(set) var devices: [ICCameraDevice] = []
    private(set) var selectedDevice: ICCameraDevice?
    private(set) var deviceState = DeviceState.none
    private(set) var entries: [CameraEntry] = []
    private(set) var phase = Phase.idle
    private(set) var resultMessage: String?
    let uploadBatch: UploadBatch

    var isImporting: Bool { phase != .idle }
    var selectedEntries: [CameraEntry] { entries.filter(\.isSelected) }

    @ObservationIgnored private var browser: ICDeviceBrowser?
    @ObservationIgnored private var ledger: ImportLedger
    @ObservationIgnored private var entriesByID: [ObjectIdentifier: CameraEntry] = [:]
    @ObservationIgnored private var deviceID = ""
    @ObservationIgnored private var windowVisible = false
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailQueue: [CameraEntry] = []
    @ObservationIgnored private var thumbnailsInFlight = 0
    @ObservationIgnored private var importRoot: URL?

    private static let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("ImmichImport", isDirectory: true)

    init(uploadBatch: UploadBatch, ledger: ImportLedger = ImportLedger(fileURL: ImportLedger.defaultFileURL)) {
        self.uploadBatch = uploadBatch
        self.ledger = ledger
        super.init()
        // Leftovers from an import that was interrupted by quitting or a crash.
        let base = Self.tempBase
        Task.detached { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: - Window lifecycle

    func windowOpened() {
        windowVisible = true
        guard browser == nil else { return }
        let browser = ICDeviceBrowser()
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(
            rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        self.browser = browser
        browser.start()
        fpLog.info("Device import: browsing for cameras")
    }

    func windowClosed() {
        windowVisible = false
        if !isImporting { tearDown() }
    }

    /// Called at quit. A running upload is handled by the app's own quit prompt.
    func prepareForTermination() {
        guard phase != .idle, phase != .uploading else { return }
        cancel()
    }

    private func tearDown() {
        select(nil)
        browser?.stop()
        browser?.delegate = nil
        browser = nil
        devices = []
        resultMessage = nil
    }

    // MARK: - Device selection

    func select(_ device: ICCameraDevice?) {
        guard device !== selectedDevice, !isImporting else { return }
        closeSelectedDevice()
        selectedDevice = device
        entries = []
        entriesByID = [:]
        thumbnailQueue = []
        resultMessage = nil
        guard let device else { deviceState = .none; return }
        deviceID = device.serialNumberString ?? device.uuidString ?? device.name ?? "unknown"
        deviceState = .opening
        device.delegate = self
        device.mediaPresentation = .originalAssets
        device.requestOpenSession()
    }

    private func closeSelectedDevice() {
        guard let device = selectedDevice else { return }
        if device.hasOpenSession { device.requestCloseSession() }
        device.delegate = nil
        selectedDevice = nil
    }

    // MARK: - Selection helpers

    func selectAll(in visible: [CameraEntry]) { visible.forEach { $0.isSelected = true } }
    func selectNew(in visible: [CameraEntry]) { visible.forEach { $0.isSelected = !$0.isImported } }
    func deselectAll() { entries.forEach { $0.isSelected = false } }

    // MARK: - Thumbnails

    func wantThumbnail(_ entry: CameraEntry) {
        guard entry.thumbnail == nil, entry.thumbnailState == .idle else { return }
        entry.thumbnailState = .queued
        thumbnailQueue.append(entry)
        pumpThumbnails()
    }

    func cancelThumbnail(_ entry: CameraEntry) {
        guard entry.thumbnailState == .queued else { return }
        thumbnailQueue.removeAll { $0 === entry }
        entry.thumbnailState = .idle
    }

    private func pumpThumbnails() {
        // Newest request first: cells that just scrolled into view matter most.
        while thumbnailsInFlight < 4, let entry = thumbnailQueue.popLast() {
            entry.thumbnailState = .loading
            thumbnailsInFlight += 1
            entry.file.requestThumbnailData(options: [.imageSourceThumbnailMaxPixelSize: 320]) { data, _ in
                let image = data.flatMap { NSImage(data: $0) }
                Task { @MainActor in
                    self.thumbnailsInFlight -= 1
                    entry.thumbnail = image
                    entry.thumbnailState = image == nil ? .failed : .done
                    self.pumpThumbnails()
                }
            }
        }
    }

    // MARK: - Import

    /// Downloads the selected files in bounded chunks, uploads each chunk through the
    /// app's UploadBatch, and only then records, and optionally deletes, what succeeded.
    func startImport(deleteAfter: Bool, canStart: () -> Bool) {
        guard !isImporting, let device = selectedDevice else { return }
        let chosen = selectedEntries
        guard !chosen.isEmpty else { return }
        guard canStart() else { return }
        guard AppConfig.isConfigured else {
            resultMessage = "Set up your Immich server in Settings before importing."
            return
        }
        guard !uploadBatch.isRunning else {
            resultMessage = "Another upload is running. Try again when it finishes."
            return
        }
        cancelRequested = false
        resultMessage = nil
        phase = .downloading(done: 0, total: chosen.count)
        importTask = Task { await runImport(device: device, chosen: chosen, deleteAfter: deleteAfter) }
    }

    func cancel() {
        guard isImporting else { return }
        cancelRequested = true
        if phase == .uploading { uploadBatch.cancel() } else { selectedDevice?.cancelDownload() }
    }

    private func runImport(device: ICCameraDevice, chosen: [CameraEntry], deleteAfter: Bool) async {
        let root = Self.tempBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
        importRoot = root
        var done: [CameraEntry] = []
        var failedCount = 0

        let plan = ImportChunker.chunks(of: chosen.map { .init(name: $0.name, size: $0.size) })
        var processed = 0
        outer: for (chunkIndex, indices) in plan.enumerated() {
            if cancelRequested { break }
            let chunkDir = root.appendingPathComponent("chunk\(chunkIndex)", isDirectory: true)
            var urls: [URL: CameraEntry] = [:]
            for index in indices {
                if cancelRequested { break outer }
                let entry = chosen[index]
                phase = .downloading(done: processed, total: chosen.count)
                let dir = chunkDir.appendingPathComponent(String(index), isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let saved = try await download(entry.file, into: dir)
                    urls[dir.appendingPathComponent(saved)] = entry
                } catch {
                    if cancelRequested { break outer }
                    failedCount += 1
                    fpLog.error("Device import: download of \(entry.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
                processed += 1
            }
            guard !urls.isEmpty else { continue }

            phase = .uploading
            uploadBatch.start(urls: Array(urls.keys))
            await uploadBatch.waitForCompletion()
            let failedNames = Set(uploadBatch.failures.map(\.filename))
            let succeeded = urls.filter { !failedNames.contains($0.key.lastPathComponent) }.map(\.value)
            failedCount += urls.count - succeeded.count
            record(succeeded)
            done += succeeded
            try? FileManager.default.removeItem(at: chunkDir)
            if uploadBatch.wasCancelled { cancelRequested = true }
        }

        var deletedCount = 0
        var deleteFailedCount = 0
        if deleteAfter, !done.isEmpty {
            phase = .deleting
            (deletedCount, deleteFailedCount) = await delete(done.map(\.file), from: device)
        }

        try? FileManager.default.removeItem(at: root)
        importRoot = nil
        resultMessage = Self.summary(imported: done.count, failed: failedCount,
                                     total: chosen.count, cancelled: cancelRequested,
                                     deleted: deleteAfter ? deletedCount : nil,
                                     deleteFailed: deleteFailedCount)
        fpLog.info("Device import finished: \(done.count) imported, \(failedCount) failed")
        phase = .idle
        importTask = nil
        if !windowVisible { tearDown() }
    }

    static func summary(imported: Int, failed: Int, total: Int, cancelled: Bool,
                        deleted: Int?, deleteFailed: Int) -> String {
        var parts = ["Imported \(imported) of \(total)."]
        if cancelled { parts.append("Stopped before finishing.") }
        if failed > 0 { parts.append("\(failed) failed and stay selected for retry.") }
        if let deleted {
            parts.append("Deleted \(deleted) from the device.")
            if deleteFailed > 0 { parts.append("\(deleteFailed) could not be deleted.") }
        }
        return parts.joined(separator: " ")
    }

    private func record(_ succeeded: [CameraEntry]) {
        guard !succeeded.isEmpty else { return }
        do { try ledger.insert(succeeded.map(\.key)) }
        catch { fpLog.error("Device import: saving ledger failed: \(error.localizedDescription, privacy: .public)") }
        for entry in succeeded {
            entry.isImported = true
            entry.isSelected = false
        }
    }

    private func download(_ file: ICCameraFile, into directory: URL) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = file.requestDownload(options: [.downloadsDirectoryURL: directory,
                                               .overwrite: true,
                                               ICDownloadOption(rawValue: "ICAdjustCreationDate"): true]) { name, error in
                if let name { continuation.resume(returning: name) }
                else { continuation.resume(throwing: error ?? URLError(.cannotCreateFile)) }
            }
        }
    }

    private func delete(_ files: [ICCameraFile], from device: ICCameraDevice) async -> (deleted: Int, failed: Int) {
        await withCheckedContinuation { continuation in
            _ = device.requestDeleteFiles(files, deleteFailed: { _ in }, completion: { result, _ in
                let deleted = result[.successful]?.count ?? 0
                let failed = result[.failed]?.count ?? 0
                continuation.resume(returning: (deleted, failed))
            })
        }
    }

    // MARK: - Entries

    private func ingest(_ items: [ICCameraItem], sort: Bool = false) {
        var added = false
        for case let file as ICCameraFile in items {
            guard entriesByID[ObjectIdentifier(file)] == nil, Self.isMedia(file) else { continue }
            let entry = CameraEntry(file: file, deviceID: deviceID, isImported: false)
            entry.isImported = ledger.contains(entry.key)
            entriesByID[entry.id] = entry
            entries.append(entry)
            added = true
        }
        if added && sort { entries.sort(by: Self.newestFirst) }
    }

    private static func newestFirst(_ a: CameraEntry, _ b: CameraEntry) -> Bool {
        switch (a.created, b.created) {
        case let (x?, y?) where x != y: return x > y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.name < b.name
        }
    }

    private static func isMedia(_ file: ICCameraFile) -> Bool {
        guard let type = file.uti.flatMap(UTType.init) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }

    // MARK: - ICDeviceBrowserDelegate

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        Task { @MainActor in
            guard !self.devices.contains(where: { $0 === camera }) else { return }
            self.devices.append(camera)
            fpLog.info("Device import: found \(camera.name ?? "device", privacy: .public)")
            if self.selectedDevice == nil { self.select(camera) }
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        Task { @MainActor in self.deviceRemoved(device) }
    }

    private func deviceRemoved(_ device: ICDevice) {
        devices.removeAll { $0 === device }
        guard device === selectedDevice else { return }
        if isImporting { cancel() }
        selectedDevice = nil
        entries = []
        entriesByID = [:]
        deviceState = .none
        if let next = devices.first { select(next) }
    }

    // MARK: - ICDeviceDelegate

    nonisolated func didRemove(_ device: ICDevice) {
        Task { @MainActor in self.deviceRemoved(device) }
    }

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        Task { @MainActor in
            guard device === self.selectedDevice else { return }
            if let error {
                fpLog.error("Device import: open session failed: \(error.localizedDescription, privacy: .public)")
                self.deviceState = .failed(error.localizedDescription)
            } else if (device as? ICCameraDevice)?.isAccessRestrictedAppleDevice == true {
                self.deviceState = .restricted
            } else {
                self.deviceState = .loading
            }
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}

    nonisolated func device(_ device: ICDevice, didEncounterError error: Error?) {
        guard let error else { return }
        fpLog.error("Device import: device error: \(error.localizedDescription, privacy: .public)")
    }

    // MARK: - ICCameraDeviceDelegate

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        Task { @MainActor in
            guard camera === self.selectedDevice else { return }
            self.ingest(items)
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        Task { @MainActor in
            guard camera === self.selectedDevice else { return }
            let ids = Set(items.map { ObjectIdentifier($0) })
            self.entries.removeAll { ids.contains($0.id) }
            ids.forEach { self.entriesByID[$0] = nil }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                                  for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                                  for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        Task { @MainActor in
            guard device === self.selectedDevice else { return }
            self.deviceState = .loading
        }
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        Task { @MainActor in
            guard device === self.selectedDevice else { return }
            self.deviceState = .restricted
        }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        Task { @MainActor in
            guard device === self.selectedDevice else { return }
            self.ingest(device.mediaFiles ?? [])
            self.entries.sort(by: Self.newestFirst)
            self.deviceState = .ready
            fpLog.info("Device import: catalog ready, \(self.entries.count) media files")
        }
    }
}
