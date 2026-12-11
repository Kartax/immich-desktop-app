import AppIntents
import AppKit
import UniformTypeIdentifiers

// Shortcuts actions. Each one runs in the app's process and talks to the server with
// the app's saved connection, so the app must be set up first.

enum ShortcutError: Error, CustomLocalizedStringResourceConvertible {
    case notConnected
    case noFiles
    case uploadFailed(String, String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notConnected:
            return "Immich Desktop isn't connected to a server. Open its settings first."
        case .noFiles:
            return "No files were given."
        case .uploadFailed(let name, let reason):
            return "\(name) couldn't be uploaded: \(reason)"
        }
    }
}

private func connectedClient() throws -> ImmichClient {
    guard let client = ImmichClient() else { throw ShortcutError.notConnected }
    return client
}

// MARK: - Entities

struct PhotoEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Immich Photo")
    static var defaultQuery = PhotoQuery()

    var id: String

    @Property(title: "File Name")
    var fileName: String

    @Property(title: "Is Video")
    var isVideo: Bool

    @Property(title: "Date Taken")
    var dateTaken: Date?

    @Property(title: "Favorite")
    var isFavorite: Bool

    @Property(title: "Place")
    var place: String?

    @Property(title: "Description")
    var caption: String?

    init(_ asset: ImmichAsset) {
        id = asset.id
        fileName = asset.originalFileName
        isVideo = asset.type == "VIDEO"
        dateTaken = ShortcutPhotos.takenDate(asset)
        isFavorite = asset.isFavorite ?? false
        let parts = [asset.exifInfo?.city, asset.exifInfo?.country].compactMap { $0 }.filter { !$0.isEmpty }
        place = parts.isEmpty ? nil : parts.joined(separator: ", ")
        let text = asset.exifInfo?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        caption = text?.isEmpty == false ? text : nil
    }

    var displayRepresentation: DisplayRepresentation {
        let subtitle = [dateTaken?.formatted(date: .abbreviated, time: .shortened), place]
            .compactMap { $0 }.joined(separator: " · ")
        return DisplayRepresentation(
            title: "\(fileName)",
            subtitle: subtitle.isEmpty ? nil : "\(subtitle)",
            image: .init(systemName: isVideo ? "video" : "photo"))
    }
}

struct PhotoQuery: EntityStringQuery {
    func entities(for identifiers: [PhotoEntity.ID]) async throws -> [PhotoEntity] {
        try await connectedClient().assets(ids: identifiers).map(PhotoEntity.init)
    }

    /// Typing in a photo parameter runs a smart search.
    func entities(matching string: String) async throws -> [PhotoEntity] {
        var request = ShortcutPhotos.SearchRequest()
        request.text = string
        request.limit = 30
        return try await ShortcutPhotos.find(request, client: connectedClient()).map(PhotoEntity.init)
    }

    func suggestedEntities() async throws -> [PhotoEntity] {
        var request = ShortcutPhotos.SearchRequest()
        request.limit = 30
        return try await ShortcutPhotos.find(request, client: connectedClient()).map(PhotoEntity.init)
    }
}

struct AlbumEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Immich Album")
    static var defaultQuery = AlbumQuery()

    var id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Item Count")
    var itemCount: Int

    init(_ album: ImmichAlbum) {
        id = album.id
        name = album.albumName
        itemCount = album.assetCount ?? 0
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)",
                              subtitle: "\(itemCount) items",
                              image: .init(systemName: "rectangle.stack"))
    }
}

struct AlbumQuery: EntityStringQuery {
    func entities(for identifiers: [AlbumEntity.ID]) async throws -> [AlbumEntity] {
        let wanted = Set(identifiers)
        return try await connectedClient().albums().filter { wanted.contains($0.id) }.map(AlbumEntity.init)
    }

    func entities(matching string: String) async throws -> [AlbumEntity] {
        try await connectedClient().albums()
            .filter { $0.albumName.localizedCaseInsensitiveContains(string) }
            .map(AlbumEntity.init)
    }

    func suggestedEntities() async throws -> [AlbumEntity] {
        try await connectedClient().albums()
            .sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
            .map(AlbumEntity.init)
    }
}

// MARK: - Options

enum MediaKindAppEnum: String, AppEnum {
    case any, photo, video
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Media Type")
    static var caseDisplayRepresentations: [MediaKindAppEnum: DisplayRepresentation] = [
        .any: "Photos and Videos", .photo: "Photos", .video: "Videos",
    ]
}

enum VersionAppEnum: String, AppEnum {
    case original, edited
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Version")
    static var caseDisplayRepresentations: [VersionAppEnum: DisplayRepresentation] = [
        .original: "Original", .edited: "Edited",
    ]
}

enum FormatAppEnum: String, AppEnum {
    case original, jpeg, heic, png
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Format")
    static var caseDisplayRepresentations: [FormatAppEnum: DisplayRepresentation] = [
        .original: "Original Format", .jpeg: "JPEG", .heic: "HEIC", .png: "PNG",
    ]
}

// MARK: - Actions

struct FindPhotosIntent: AppIntent {
    static var title: LocalizedStringResource = "Find Immich Photos"
    static var description = IntentDescription(
        "Finds photos and videos on your Immich server. Search text uses Immich's smart search, for example \"dog on a beach\"; without it the newest items come first.")

    @Parameter(title: "Search Text")
    var text: String?

    @Parameter(title: "Album")
    var album: AlbumEntity?

    @Parameter(title: "Type", default: .any)
    var mediaKind: MediaKindAppEnum

    @Parameter(title: "Favorites Only", default: false)
    var favoritesOnly: Bool

    @Parameter(title: "Taken After")
    var takenAfter: Date?

    @Parameter(title: "Taken Before")
    var takenBefore: Date?

    @Parameter(title: "Limit", default: 20, inclusiveRange: (1, 1000))
    var limit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Find \(\.$limit) Immich items matching \(\.$text)") {
            \.$album
            \.$mediaKind
            \.$favoritesOnly
            \.$takenAfter
            \.$takenBefore
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[PhotoEntity]> {
        var request = ShortcutPhotos.SearchRequest()
        request.text = text
        request.albumID = album?.id
        request.mediaKind = ShortcutPhotos.MediaKind(rawValue: mediaKind.rawValue) ?? .any
        request.favoritesOnly = favoritesOnly
        request.takenAfter = takenAfter
        request.takenBefore = takenBefore
        request.limit = limit
        let assets = try await ShortcutPhotos.find(request, client: connectedClient())
        return .result(value: assets.map(PhotoEntity.init))
    }
}

struct GetPhotoFilesIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Immich Photo Files"
    static var description = IntentDescription(
        "Downloads photos and videos from Immich as files, optionally converted, made smaller or without their location.")

    @Parameter(title: "Photos")
    var photos: [PhotoEntity]

    @Parameter(title: "Version", default: .original)
    var version: VersionAppEnum

    @Parameter(title: "Format", default: .original)
    var format: FormatAppEnum

    @Parameter(title: "Longest Edge (px)", description: "Leave empty for full size.",
               inclusiveRange: (64, 16384))
    var maxPixelSize: Int?

    @Parameter(title: "Remove Location", default: false)
    var removeLocation: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Get files of \(\.$photos)") {
            \.$version
            \.$format
            \.$maxPixelSize
            \.$removeLocation
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let client = try connectedClient()
        var options = ExportOptions()
        options.version = version == .edited ? .edited : .original
        options.format = ExportOptions.Format(rawValue: format.rawValue) ?? .original
        options.maxPixelSize = maxPixelSize
        options.removeLocation = removeLocation
        let directory = try ShortcutPhotos.outputDirectory()
        let assets = try await client.assets(ids: photos.map(\.id))
        var files: [IntentFile] = []
        for asset in assets {
            let file = try await ShortcutPhotos.exportFile(asset, options: options,
                                                           into: directory, client: client)
            files.append(IntentFile(fileURL: file.url, filename: file.fileName,
                                    type: UTType(filenameExtension: file.url.pathExtension)))
        }
        return .result(value: files)
    }
}

struct UploadToImmichIntent: AppIntent {
    static var title: LocalizedStringResource = "Upload to Immich"
    static var description = IntentDescription(
        "Uploads photos and videos to your Immich server, optionally adding them to an album. Files already on the server are not uploaded again.")

    @Parameter(title: "Files", supportedTypeIdentifiers: ["public.image", "public.movie"])
    var files: [IntentFile]

    @Parameter(title: "Album")
    var album: AlbumEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Upload \(\.$files) to Immich") {
            \.$album
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[PhotoEntity]> {
        guard !files.isEmpty else { throw ShortcutError.noFiles }
        let client = try connectedClient()
        let directory = try ShortcutPhotos.outputDirectory()
        var uploaded: [ImmichAsset] = []
        for file in files {
            let name = file.filename.isEmpty ? "Upload" : file.filename
            // Read a file in place when Shortcuts passes one, so large videos are not
            // loaded into memory; otherwise write its data to a temporary file.
            let source: URL
            var temporary: URL? = nil
            let scoped = file.fileURL?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { file.fileURL?.stopAccessingSecurityScopedResource() } }
            if let url = file.fileURL, FileManager.default.isReadableFile(atPath: url.path) {
                source = url
            } else {
                source = ShortcutPhotos.uniqueURL(in: directory, name: name)
                try file.data.write(to: source)
                temporary = source
            }
            defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
            do {
                uploaded.append(try await client.uploadFile(at: source, filename: name).asset)
            } catch {
                throw ShortcutError.uploadFailed(name, error.localizedDescription)
            }
        }
        if let album {
            try await client.addAssets(ids: uploaded.map(\.id), toAlbum: album.id)
        }
        return .result(value: uploaded.map(PhotoEntity.init))
    }
}

struct AddToAlbumIntent: AppIntent {
    static var title: LocalizedStringResource = "Add to Immich Album"
    static var description = IntentDescription("Adds photos and videos to an Immich album.")

    @Parameter(title: "Photos")
    var photos: [PhotoEntity]

    @Parameter(title: "Album")
    var album: AlbumEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$photos) to \(\.$album)")
    }

    func perform() async throws -> some IntentResult {
        try await connectedClient().addAssets(ids: photos.map(\.id), toAlbum: album.id)
        return .result()
    }
}

struct CreateAlbumIntent: AppIntent {
    static var title: LocalizedStringResource = "Create Immich Album"
    static var description = IntentDescription("Creates an Immich album, optionally with photos in it.")

    @Parameter(title: "Name")
    var name: String

    @Parameter(title: "Photos")
    var photos: [PhotoEntity]?

    static var parameterSummary: some ParameterSummary {
        Summary("Create album \(\.$name) with \(\.$photos)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<AlbumEntity> {
        let album = try await connectedClient().createAlbum(name: name,
                                                             assetIDs: photos?.map(\.id) ?? [])
        return .result(value: AlbumEntity(album))
    }
}

struct ShowPhotoIntent: AppIntent {
    static var title: LocalizedStringResource = "Show in Immich Desktop"
    static var description = IntentDescription("Opens a photo or video in the Immich Desktop gallery.")
    static var openAppWhenRun = true

    @Parameter(title: "Photo")
    var photo: PhotoEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$photo) in Immich Desktop")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        (NSApp.delegate as? AppDelegate)?.showAsset(id: photo.id)
        return .result()
    }
}

struct ImmichShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: FindPhotosIntent(),
                    phrases: ["Find photos in \(.applicationName)",
                              "Search \(.applicationName)"],
                    shortTitle: "Find Photos",
                    systemImageName: "magnifyingglass")
        AppShortcut(intent: UploadToImmichIntent(),
                    phrases: ["Upload to \(.applicationName)"],
                    shortTitle: "Upload to Immich",
                    systemImageName: "arrow.up.circle")
    }
}
