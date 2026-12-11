import SwiftUI

/// The gallery sidebar's sections, in the order and with the symbols of Immich's web app.
enum GallerySection: String, CaseIterable, Identifiable {
    case photos, recentlyAdded, explore, people, memories, map, albums, tags, sharedLinks, favorites, archive, locked, duplicates, trash, videos, livePhotos

    /// Listed under a "Media Types" heading, as in Photos.
    static let mediaTypes: [Self] = [.videos, .livePhotos]
    static var library: [Self] { allCases.filter { !mediaTypes.contains($0) } }

    var id: Self { self }

    var title: String {
        switch self {
        case .photos: "Photos"
        case .recentlyAdded: "Recently Added"
        case .videos: "Videos"
        case .livePhotos: "Live Photos"
        case .explore: "Explore"
        case .people: "People"
        case .albums: "Albums"
        case .tags: "Tags"
        case .sharedLinks: "Shared Links"
        case .favorites: "Favorites"
        case .archive: "Archive"
        case .locked: "Locked Folder"
        case .memories: "Memories"
        case .map: "Map"
        case .duplicates: "Duplicates"
        case .trash: "Trash"
        }
    }

    var symbol: String {
        switch self {
        case .photos: "photo.on.rectangle"
        case .recentlyAdded: "clock.badge.plus"
        case .videos: "video"
        case .livePhotos: "livephoto"
        case .explore: "sparkle.magnifyingglass"
        case .people: "person.2"
        case .albums: "rectangle.stack"
        case .tags: "tag"
        case .sharedLinks: "link"
        case .favorites: "heart"
        case .archive: "archivebox"
        case .locked: "lock"
        case .memories: "clock.arrow.circlepath"
        case .map: "map"
        case .duplicates: "square.on.square"
        case .trash: "trash"
        }
    }

    /// The Asset list the section shows directly; nil for sections that first show
    /// a collection (albums, people, places) to open.
    var source: GalleryViewModel.Source? {
        switch self {
        case .photos: .timeline
        case .recentlyAdded: .recentlyAdded
        case .videos: .mediaType(.video)
        case .livePhotos: .mediaType(.livePhoto)
        case .favorites: .favorites
        case .archive: .archive
        case .trash: .trash
        case .explore, .people, .albums, .tags, .locked, .sharedLinks, .memories, .map, .duplicates: nil
        }
    }
}

/// An album, person or place opened from Albums or Explore.
struct GalleryCollection: Hashable {
    let source: GalleryViewModel.Source
    let title: String
}

/// Album covers; opening one lists its Assets.
struct AlbumsGrid: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void
    let onShare: (ShareRequest) -> Void

    @State private var albums: [ImmichAlbum]?
    @State private var failure: String?
    @State private var actionError: String?
    @State private var creating = false
    @State private var renaming: ImmichAlbum?
    @State private var deleting: ImmichAlbum?
    @State private var offline = AppConfig.offlineAlbums
    @State private var nameField = ""

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Load Albums", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let albums, albums.isEmpty {
                ContentUnavailableView {
                    Label("No Albums", systemImage: "rectangle.stack")
                } actions: {
                    Button("New Album…") { startCreating() }
                }
            } else if let albums {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 18)], spacing: 22) {
                        ForEach(albums) { album in
                            Button {
                                onOpen(GalleryCollection(source: .album(id: album.id), title: album.albumName))
                            } label: {
                                CoverTile(loader: loader, assetID: album.albumThumbnailAssetId,
                                          title: album.albumName,
                                          subtitle: subtitle(for: album))
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Share Link…") {
                                    onShare(ShareRequest(target: .album(id: album.id), subject: "“\(album.albumName)”"))
                                }
                                Toggle("Keep Downloaded", isOn: Binding(
                                    get: { offline.isPinned(album.id) },
                                    set: { setOffline(album.id, $0) }))
                                Button("Rename…") {
                                    nameField = album.albumName
                                    renaming = album
                                }
                                Button("Delete Album…", role: .destructive) { deleting = album }
                            }
                        }
                    }
                    .padding(20)
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack {
                        Spacer()
                        Button("New Album…", systemImage: "plus") { startCreating() }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            } else {
                ProgressView("Loading Albums…")
            }
        }
        .task { await load() }
        .alert("New Album", isPresented: $creating) {
            TextField("Album name", text: $nameField)
            Button("Create") { run { _ = try await $0.createAlbum(name: trimmedName) } }
                .disabled(trimmedName.isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Album", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Album name", text: $nameField)
            Button("Rename") {
                if let album = renaming { run { try await $0.renameAlbum(id: album.id, to: trimmedName) } }
            }
            .disabled(trimmedName.isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \u{201C}\(deleting?.albumName ?? "")\u{201D}?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete Album", role: .destructive) {
                if let album = deleting {
                    run {
                        try await $0.deleteAlbum(id: album.id)
                        await MainActor.run { setOffline(album.id, false) }
                    }
                }
            }
        } message: {
            Text("The album is deleted. Its photos and videos stay in your library.")
        }
        .alert("Couldn't Change the Album", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var trimmedName: String { nameField.trimmingCharacters(in: .whitespaces) }

    private func startCreating() {
        nameField = ""
        creating = true
    }

    /// Runs an album change, then reloads the albums to show it.
    private func subtitle(for album: ImmichAlbum) -> String? {
        let count = album.assetCount.map { "\($0) \($0 == 1 ? "item" : "items")" }
        guard offline.isPinned(album.id) else { return count }
        return [count, "Kept downloaded"].compactMap { $0 }.joined(separator: " · ")
    }

    private func setOffline(_ albumID: String, _ keep: Bool) {
        guard AppConfig.setAlbumOffline(albumID, keep) else { return }
        offline = AppConfig.offlineAlbums
        Task { await DomainManager.signalOfflineAlbumChanges() }
    }

    private func run(_ action: @escaping (ImmichClient) async throws -> Void) {
        guard let client = loader.client else { return }
        Task {
            do {
                try await action(client)
            } catch {
                actionError = error.localizedDescription
            }
            await load()
        }
    }

    private func load() async {
        failure = nil
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            return
        }
        do {
            albums = try await client.albums()
                .sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// People and places, as on Immich's web Explore page.
struct ExploreView: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void

    @State private var people: [ImmichPerson]?
    @State private var places: [ImmichAsset]?
    @State private var failure: String?

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Load Explore", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if people == nil || places == nil {
                ProgressView("Loading…")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        if let people, !people.isEmpty { peopleRow(people) }
                        if let places, !places.isEmpty { placesGrid(places) }
                        if people?.isEmpty == true && places?.isEmpty == true {
                            ContentUnavailableView("Nothing to Explore Yet", systemImage: "sparkle.magnifyingglass",
                                                   description: Text("People and places appear once Immich has processed your library."))
                        }
                    }
                    .padding(20)
                }
            }
        }
        .task { await load() }
    }

    private func peopleRow(_ people: [ImmichPerson]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("People").font(.title3.weight(.semibold))
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(people, id: \.id) { person in
                        Button {
                            onOpen(GalleryCollection(source: .person(id: person.id), title: person.name ?? ""))
                        } label: {
                            VStack(spacing: 6) {
                                AsyncTileImage { try await loader.personImage(for: person.id) }
                                    .frame(width: 96, height: 96)
                                    .clipShape(Circle())
                                Text(person.name ?? "")
                                    .font(.callout)
                                    .lineLimit(1)
                                    .frame(width: 104)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private func placesGrid(_ places: [ImmichAsset]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Places").font(.title3.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                ForEach(places) { place in
                    if let city = place.exifInfo?.city, let country = place.exifInfo?.country {
                        Button {
                            onOpen(GalleryCollection(source: .city(city: city, country: country), title: city))
                        } label: {
                            AsyncTileImage { try await loader.image(for: place.id) }
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(alignment: .bottomLeading) {
                                    Text(city)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .shadow(radius: 3)
                                        .lineLimit(2)
                                        .padding(8)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("\(city), \(country)")
                    }
                }
            }
        }
    }

    private func load() async {
        failure = nil
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            return
        }
        do {
            async let loadedPeople = client.people()
            async let loadedPlaces = client.citiesWithCover()
            people = try await loadedPeople
            places = try await loadedPlaces.sorted {
                ($0.exifInfo?.city ?? "").localizedStandardCompare($1.exifInfo?.city ?? "") == .orderedAscending
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// Square cover with a title and subtitle below, as on the web's album grid.
struct CoverTile: View {
    let loader: ThumbnailLoader
    let assetID: String?
    let title: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if let assetID {
                    AsyncTileImage { try await loader.image(for: assetID, size: .preview) }
                } else {
                    Rectangle().fill(.quaternary)
                        .overlay { Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary) }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(title).font(.headline).lineLimit(1)
            if let subtitle {
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Fills its frame with an image loaded once on appear; a placeholder until then.
struct AsyncTileImage: View {
    let load: () async throws -> NSImage
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipped()
            .task { image = try? await load() }
    }
}
