import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The "All Photos" gallery window: a lazily-paged thumbnail grid with month
/// sections, plus an in-window enlarged view (`AssetDetailView`) on click.
struct GalleryView: View {
    let downloadBatch: DownloadBatch
    let copyBatch: CopyBatch
    let deletionBatch: DeletionBatch
    let uploadBatch: UploadBatch
    let canStartOperation: () -> Bool

    @State private var model: GalleryViewModel
    @State private var loader = ThumbnailLoader()
    @State private var lockedSession = LockedSession()
    @State private var externalEditor = ExternalEditor()
    @State private var captionBatch = CaptionBatch()
    @State private var shareRequest: ShareRequest?
    @State private var selectedAssetID: String?
    @State private var scrollPosition: String?
    /// The keyboard cursor in the grid: arrow keys move it, Space or Return opens it.
    @State private var focusedAssetID: String?
    @State private var gridWidth: CGFloat = 0
    @AppStorage("galleryRowHeight") private var rowHeight = 235.0
    @State private var uploadRevision = ""
    private var selectedIndex: Int? {
        get { selectedAssetID.flatMap { id in model.assets.firstIndex { $0.id == id } } }
        nonmutating set {
            selectedAssetID = newValue.flatMap { model.assets.indices.contains($0) ? model.assets[$0].id : nil }
        }
    }
    @State private var actionPending = false
    @State private var isVisible = false
    @State private var appliedDeletionIDs = Set<String>()
    @State private var section: GallerySection? = .photos
    @State private var collection: GalleryCollection?
    @State private var searchText = ""
    @State private var updateError: String?
    @State private var confirmingEmptyTrash = false
    /// Assets waiting for the user to confirm deleting them for good.
    @State private var permanentDeletion: [ImmichAsset]?
    /// Albums offered by "Add to Album", loaded when a selection begins.
    @State private var albumChoices: [ImmichAlbum] = []
    /// Tags offered by the selection bar's Tag menu, loaded when a selection begins.
    @State private var tagChoices: [ImmichTag] = []
    /// Assets waiting for the name of a new tag to put on them.
    @State private var newTagAssets: [ImmichAsset]?
    @State private var newTagName = ""
    /// Assets waiting for a name for the new album they go into.
    @State private var newAlbumAssets: [ImmichAsset]?
    @State private var newAlbumName = ""
    /// The submitted query while search results are listed.
    @State private var searchQuery: String?

    init(downloadBatch: DownloadBatch, copyBatch: CopyBatch, deletionBatch: DeletionBatch, uploadBatch: UploadBatch,
         canStartOperation: @escaping () -> Bool) {
        self.downloadBatch = downloadBatch
        self.copyBatch = copyBatch
        self.deletionBatch = deletionBatch
        self.uploadBatch = uploadBatch
        self.canStartOperation = canStartOperation
        _model = State(initialValue: GalleryViewModel())
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $section) {
                ForEach(GallerySection.library) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
                Section("Media Types") {
                    ForEach(GallerySection.mediaTypes) { item in
                        Label(item.title, systemImage: item.symbol).tag(item)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 190, max: 260)
            // Switching lists resets the loaded Assets that running operations
            // and their retry selection refer to.
            .disabled(operationRunning || actionPending)
        } detail: {
            detail
                .navigationTitle(windowTitle)
                .toolbar {
                    // A plain slider, without the glass capsule macOS 26 puts
                    // around toolbar items.
                    if #available(macOS 26, *) {
                        ToolbarItem(placement: .primaryAction) { rowHeightSlider }
                            .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .primaryAction) { rowHeightSlider }
                    }
                }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "Search photos")
        .onSubmit(of: .search) { submitSearch() }
        .onChange(of: searchText) { _, text in
            if text.isEmpty && searchQuery != nil { endSearch() }
        }
        .background(WindowTitleSetter(title: windowTitle))
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                copyResultBanner
                captionResultBanner
                downloadResultBanner
                deletionResultBanner
                uploadResultBanner
            }
        }
        .task {
            isVisible = true
            await deletionBatch.refreshCapabilities()
            await loadInitialGallery()
            openRequestedAsset()
        }
        .onReceive(NotificationCenter.default.publisher(for: GalleryOpenRequest.notification)) { _ in
            openRequestedAsset()
        }
        .onDisappear { isVisible = false }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
            guard operationsIdle, !actionPending else { return false }
            return uploadBatch.start(providers: providers)
        }
        .background {
            GalleryKeyHandler(onCopy: {
                if let index = selectedIndex {
                    startCopy(assets: [model.assets[index]])
                } else {
                    startCopy(assets: model.selectedAssets)
                }
            }, onGridKey: handleGridKey)
        }
        .task {
            uploadRevision = UploadActivity.revision
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                let revision = UploadActivity.revision
                guard revision != uploadRevision, !operationRunning else { continue }
                await model.mergeUploadedAssets(
                    uploadBatch.connectionID == model.connectionID ? uploadBatch.uploadedAssets : [])
                uploadRevision = revision
            }
        }
        .onChange(of: deletionBatch.connectionID) { _, _ in
            guard model.connectionID != deletionBatch.connectionID else { return }
            selectedIndex = nil
            loader = ThumbnailLoader()
            appliedDeletionIDs = []
            Task { await loadInitialGallery() }
        }
        .onChange(of: deletionBatch.successfulAssetIDs) { _, _ in
            applyConfirmedDeletions()
        }
        .onChange(of: deletionBatch.result) { _, _ in
            applyConfirmedDeletions()
            restoreRetryableSelection()
        }
        .onChange(of: operationRunning) { _, running in
            model.setPagingSuspended(running)
        }
        .onChange(of: downloadBatch.successfulAssetIDs) { _, completedIDs in
            model.removeSelectedAssets(completedIDs)
        }
        .onChange(of: downloadBatch.result) { _, _ in
            restoreRetryableSelection()
        }
        .sheet(item: $shareRequest) { request in
            if let client = loader.client {
                ShareLinkSheet(request: request, client: client) { shareRequest = nil }
            }
        }
        .alert("Couldn't Update Assets", isPresented: Binding(
            get: { updateError != nil }, set: { if !$0 { updateError = nil } })) {
            Button("OK") {}
        } message: {
            Text(updateError ?? "")
        }
        // The viewer leaves the cursor on the last Asset it showed.
        .onChange(of: selectedAssetID) { _, id in
            if let id { focusedAssetID = id }
        }
        .onChange(of: model.source) { _, _ in focusedAssetID = nil }
        .onChange(of: section) { _, newSection in
            selectedIndex = nil
            collection = nil
            if newSection != nil {
                searchQuery = nil
                searchText = ""
            }
            if let source = newSection?.source { show(source) }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch (section, collection) {
        case (.albums, nil):
            AlbumsGrid(loader: loader, onOpen: open, onShare: { shareRequest = $0 })
        case (.explore, nil):
            ExploreView(loader: loader, onOpen: open)
        case (.people, nil):
            PeopleView(loader: loader, onOpen: open)
        case (.tags, nil):
            TagsView(loader: loader, onOpen: open)
        case (.memories, nil):
            MemoriesView(loader: loader, onOpen: open)
        case (.map, nil):
            PhotoMapView(loader: loader, onOpen: open)
        case (.duplicates, nil):
            DuplicatesView(loader: loader, deletionBatch: deletionBatch)
        case (.sharedLinks, nil):
            SharedLinksView(loader: loader)
        case (.locked, nil):
            LockedFolderView(session: lockedSession)
        default:
            assetBrowser
                // Fill the pane so the header stays on top while the list loads.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if selectedIndex == nil {
                        if let searchQuery {
                            searchHeader(searchQuery)
                        } else if let collection {
                            collectionHeader(collection)
                        } else if section == .trash {
                            trashHeader
                        }
                    }
                }
        }
    }

    private func collectionHeader(_ collection: GalleryCollection) -> some View {
        HStack(spacing: 8) {
            Button {
                self.collection = nil
            } label: {
                Label(section?.title ?? "Back", systemImage: "chevron.left")
            }
            .buttonStyle(.borderless)
            .disabled(operationRunning || actionPending)
            Text(collection.title)
                .font(.title2.weight(.semibold))
                .lineLimit(1)
            Spacer()
            if case .album(let albumID) = collection.source {
                Button("Share Link…", systemImage: "link") {
                    shareRequest = ShareRequest(target: .album(id: albumID), subject: "“\(collection.title)”")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var trashHeader: some View {
        HStack(spacing: 8) {
            Text("Trash")
                .font(.title2.weight(.semibold))
            Spacer()
            Button("Restore All") { runTrashAction { try await $0.restoreAllFromTrash() } }
                .disabled(!canManageTrash || model.assets.isEmpty)
            Button("Empty Trash…", role: .destructive) { confirmingEmptyTrash = true }
                .disabled(!canManageTrash || model.assets.isEmpty)
        }
        .buttonStyle(.borderless)
        .help(deletionBatch.permission == .missing
              ? "Needs the API key's asset.delete permission" : "")
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .confirmationDialog("Empty the Trash?", isPresented: $confirmingEmptyTrash) {
            Button("Empty Trash", role: .destructive) { runTrashAction { try await $0.emptyTrash() } }
        } message: {
            Text("Every Asset in the Trash is deleted for good. This can't be undone.")
        }
    }

    /// Trash actions need the key's asset.delete permission, not asset.update.
    private var canManageTrash: Bool {
        deletionBatch.permission != .missing && !operationRunning && !actionPending
    }

    /// Restore All and Empty Trash act on the server's whole trash, then reload it.
    private func runTrashAction(_ action: @escaping (ImmichClient) async throws -> Void) {
        guard canManageTrash, let client = loader.client else { return }
        actionPending = true
        Task {
            defer { actionPending = false }
            do {
                try await action(client)
            } catch {
                updateError = error.localizedDescription
            }
            await model.show(.trash)
        }
    }

    private var windowTitle: String {
        if searchQuery != nil { return "Search" }
        return collection?.title ?? section?.title ?? "Immich Desktop"
    }

    private func searchHeader(_ query: String) -> some View {
        HStack(spacing: 8) {
            Text("Results for \u{201C}\(query)\u{201D}")
                .font(.title2.weight(.semibold))
                .lineLimit(1)
            Spacer()
            Button("Clear") { endSearch() }
                .buttonStyle(.borderless)
                .disabled(operationRunning || actionPending)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// Lists smart-search results in place of the selected section. Like the
    /// sidebar, a search replaces the loaded Assets, so it waits for operations.
    private func submitSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !operationRunning, !actionPending else { return }
        searchQuery = query
        section = nil
        selectedIndex = nil
        collection = nil
        show(.search(query: query))
    }

    /// Back to the timeline, as when the search field is cleared on the web.
    private func endSearch() {
        guard searchQuery != nil, !operationRunning, !actionPending else { return }
        searchQuery = nil
        searchText = ""
        section = .photos
    }

    /// Shows the Asset a Spotlight result, Shortcut or widget asked for, enlarged.
    private func openRequestedAsset() {
        guard let id = GalleryOpenRequest.pendingAssetID, !operationRunning, !actionPending else { return }
        GalleryOpenRequest.pendingAssetID = nil
        searchQuery = nil
        selectedIndex = nil
        collection = GalleryCollection(source: .assets(ids: [id]), title: "Photo")
        Task {
            await model.show(.assets(ids: [id]))
            if model.assets.first?.id == id { selectedIndex = 0 }
        }
    }

    private func open(_ collection: GalleryCollection) {
        guard !operationRunning, !actionPending else { return }
        selectedIndex = nil
        self.collection = collection
        show(collection.source)
    }

    private func show(_ source: GalleryViewModel.Source) {
        Task {
            await model.show(source)
            restoreRetryableSelection()
        }
    }

    /// The Asset list for the current source, with the enlarged view on top.
    private var assetBrowser: some View {
        ZStack {
            switch model.phase {
            case .loading:
                ProgressView("Loading Assets…")
            case .notConfigured:
                ContentUnavailableView {
                    Label("Not Configured", systemImage: "gearshape")
                } description: {
                    Text("Configure your Immich server in Settings first.")
                }
            case .empty:
                ContentUnavailableView {
                    if case .search(let query) = model.source {
                        Label("No Results for \u{201C}\(query)\u{201D}", systemImage: "magnifyingglass")
                    } else if model.source == .trash {
                        Label("Trash Is Empty", systemImage: "trash")
                    } else {
                        Label("No Assets", systemImage: "photo.on.rectangle")
                    }
                } description: {
                    if model.source == .timeline {
                        Text("Drop image or video files here to upload originals to your Immich library.")
                    }
                } actions: {
                    if model.anchor != nil {
                        Button("Show Latest") { jump(toMonth: nil) }
                    }
                }
            case .error(let message):
                ContentUnavailableView {
                    Label("Couldn't Load Assets", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Retry") {
                        selectedIndex = nil
                        Task { await loadInitialGallery() }
                    }
                }
            case .loaded:
                grid
            }

            if let index = selectedIndex {
                AssetDetailView(
                    model: model,
                    loader: loader,
                    index: index,
                    canCopy: operationsIdle && !actionPending,
                    canDownload: operationsIdle && !actionPending,
                    showDelete: deletionBatch.allowDeletions && model.source != .trash,
                    canDelete: operationsIdle && deletionBatch.canDelete && !actionPending,
                    deletePermissionMissing: deletionBatch.permission == .missing,
                    canUpdate: canUpdateAssets && model.source != .trash,
                    updatePermissionMissing: model.canUpdateAssets == false,
                    onNavigate: { selectedIndex = $0 },
                    onCopy: { startCopy(assets: [$0]) },
                    onDownload: { chooseDestinationAndStart(assets: [$0]) },
                    onDelete: { confirmDeletion(assets: [$0]) },
                    onChange: { apply($0, to: [$1]) },
                    onEdited: { asset in Task { await model.refresh(assetID: asset.id) } },
                    externalEditor: externalEditor,
                    onExternalSaved: { edited in Task { await model.mergeUploadedAssets([edited]) } },
                    onShare: { asset in
                        shareRequest = ShareRequest(target: .assets(ids: [asset.id]), subject: asset.originalFileName)
                    },
                    onClose: { selectedIndex = nil }
                )
            }
        }
        // Keep the app-owned batch observable while the gallery is still loading
        // or has temporarily failed to load its timeline.
        .overlay(alignment: .topTrailing) {
            if selectedIndex == nil {
                galleryControls
            }
        }
        .overlay(alignment: .top) {
            if selectedIndex != nil && copyBatch.isRunning {
                selectionBar.padding(.top, 52)
            }
        }
    }

    private static let tileSpacing: CGFloat = 2
    private static let gridPadding: CGFloat = 4
    private static let rowHeightRange: ClosedRange<Double> = 120...400

    /// Search results keep their relevance order in one block, without date
    /// headers, as on the web.
    private var displayedMonths: [TimelineMonth] {
        guard model.source.isSearch else { return model.sections }
        return [TimelineMonth(id: "results", title: "",
                              days: [TimelineDay(id: "results", title: "", assets: model.assets)])]
    }

    private var showsScrubber: Bool {
        model.source == .timeline && !model.yearGroups.isEmpty
    }

    private var grid: some View {
        let rowWidth = gridRowWidth
        return ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: 0) {
                LazyVStack(alignment: .leading, spacing: Self.tileSpacing,
                           pinnedViews: [.sectionHeaders]) {
                    ForEach(displayedMonths) { month in
                        Section {
                            ForEach(month.days) { day in
                                if !day.title.isEmpty {
                                    dayHeader(day.title)
                                }
                                ForEach(rows(for: day, width: rowWidth)) { row in
                                    HStack(spacing: Self.tileSpacing) {
                                        ForEach(row.tiles, id: \.asset.id) { tile in
                                            cell(for: tile.asset)
                                                .frame(width: tile.width, height: row.height)
                                        }
                                    }
                                    .padding(.horizontal, Self.gridPadding)
                                }
                            }
                        } header: {
                            if !month.title.isEmpty {
                                sectionHeader(month.title)
                            }
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.trailing, showsScrubber ? TimelineScrubber.width : 0)
                if model.isLoadingMore {
                    ProgressView()
                        .controlSize(.small)
                        .padding(12)
                }
            }
        }
        .scrollPosition(id: $scrollPosition)
        .onChange(of: focusedAssetID) { _, id in
            // Rows are the scroll targets; nil anchor scrolls only as far as needed.
            guard let id, let row = navigationRows().first(where: { $0.contains { $0.id == id } }),
                  let rowID = row.first?.id else { return }
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(rowID) }
        }
        // The scrubber takes the scroller's place on the right edge, as on the web.
        .scrollIndicators(showsScrubber ? .never : .automatic)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
        .overlay(alignment: .trailing) {
            if showsScrubber {
                TimelineScrubber(years: model.yearGroups,
                                 currentMonth: (scrollPosition ?? model.assets.first?.id).flatMap(model.monthKey(ofAssetID:)),
                                 onSelect: { jump(toMonth: $0) })
                    .padding(.vertical, 8)
            }
        }
        }
    }

    private var gridRowWidth: CGFloat {
        gridWidth - 2 * Self.gridPadding - (showsScrubber ? TimelineScrubber.width : 0)
    }

    /// The laid-out rows as the keyboard sees them, top to bottom.
    private func navigationRows() -> [[GridNavigation.Tile]] {
        displayedMonths.flatMap(\.days).flatMap { rows(for: $0, width: gridRowWidth) }.map { row in
            var x = 0.0
            return row.tiles.map { tile in
                defer { x += Double(tile.width + Self.tileSpacing) }
                return GridNavigation.Tile(id: tile.asset.id, minX: x, maxX: x + Double(tile.width))
            }
        }
    }

    private func handleGridKey(_ key: GalleryKeyHandler.GridKey, listHasFocus: Bool) -> Bool {
        guard selectedIndex == nil, case .loaded = model.phase else { return false }
        switch key {
        case .open:
            guard let id = focusedAssetID, let index = model.assets.firstIndex(where: { $0.id == id })
            else { return false }
            selectedIndex = index
        case .clear:
            guard focusedAssetID != nil else { return false }
            focusedAssetID = nil
        case .move(let direction):
            if let id = focusedAssetID, model.assets.contains(where: { $0.id == id }) {
                if let next = GridNavigation.move(from: id, direction, rows: navigationRows()) {
                    focusedAssetID = next
                }
            } else {
                // Leave the sidebar its own arrow keys until the grid has a cursor.
                guard !listHasFocus else { return false }
                focusedAssetID = scrollPosition ?? model.assets.first?.id
            }
        }
        return true
    }

    private func cell(for asset: ImmichAsset) -> some View {
        GalleryCell(
            asset: asset,
            loader: loader,
            isSelected: model.isSelected(asset.id),
            isFocused: focusedAssetID == asset.id,
            selectionDisabled: operationRunning || actionPending,
            onToggleSelection: { withShift in
                guard !operationRunning, !actionPending else { return }
                model.toggleSelection(of: asset.id, withShift: withShift)
            },
            onOpen: {
                selectedIndex = model.index(of: asset)
            }
        )
        .contextMenu {
            Button {
                startCopy(assets: model.isSelected(asset.id) ? model.selectedAssets : [asset])
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .disabled(!operationsIdle || actionPending)
        }
        .onAppear { model.loadMoreIfNeeded(after: asset) }
        .onDrag { dragProvider(for: asset) }
    }

    /// Dragging a tile to Finder or another app hands over the original, which is
    /// downloaded only when the drop lands.
    private func dragProvider(for asset: ImmichAsset) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = asset.originalFileName
        guard let client = loader.client else { return provider }
        let name = asset.originalFileName
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        let id = asset.id
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier,
                                            visibility: .all) { completion in
            let progress = Progress(totalUnitCount: 1)
            let task = Task {
                do {
                    // A folder of its own keeps the original file name without collisions.
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let file = try await client.downloadOriginal(
                        id: id, to: folder.appendingPathComponent(name))
                    progress.completedUnitCount = 1
                    completion(file, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
        }
        return provider
    }

    private struct GridRow: Identifiable {
        struct Tile { let asset: ImmichAsset; let width: CGFloat }
        let id: String
        let height: CGFloat
        let tiles: [Tile]
    }

    private func rows(for day: TimelineDay, width: CGFloat) -> [GridRow] {
        guard width > 0 else { return [] }
        let layout = JustifiedLayout.rows(
            aspectRatios: day.assets.map(\.displayAspectRatio),
            width: Double(width), targetHeight: rowHeight, spacing: Double(Self.tileSpacing))
        return layout.map { row in
            let assets = day.assets[row.range]
            return GridRow(
                id: assets.first!.id,
                height: CGFloat(row.height),
                tiles: zip(assets, row.widths).map { GridRow.Tile(asset: $0, width: CGFloat($1)) })
        }
    }

    private var rowHeightSlider: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo").font(.system(size: 9))
            Slider(value: $rowHeight, in: Self.rowHeightRange)
                .frame(width: 90)
                .controlSize(.mini)
            Image(systemName: "photo").font(.system(size: 13))
        }
        .foregroundStyle(.secondary)
        .help("Thumbnail size")
        .accessibilityLabel("Thumbnail size")
    }

    private var galleryControls: some View {
        HStack(spacing: 8) {
            if model.selectionCount > 0 || operationRunning {
                selectionBar
            }
            if model.selectionCount > 0 && !operationRunning {
                selectionActions
            }
        }
        .padding(12)
    }

    private var selectionBar: some View {
        HStack(spacing: 8) {
            if copyBatch.isRunning {
                Text("Preparing copy… \(copyBatch.completedCount) of \(copyBatch.totalCount)")
                    .monospacedDigit()
                Button("Cancel") { copyBatch.cancel() }
                    .buttonStyle(.plain)
                    .help("Cancel copy preparation")
            } else if captionBatch.isRunning {
                Text(captionBatch.progressText)
                    .monospacedDigit()
                Button("Stop") { captionBatch.cancel() }
                    .buttonStyle(.plain)
                    .help("Stop after the current Asset")
            } else if uploadBatch.isRunning {
                Text(uploadBatch.summary).lineLimit(1)
                Button("Stop") { uploadBatch.cancel() }.buttonStyle(.plain)
            } else if downloadBatch.phase == .running {
                Text(downloadProgressText)
                    .monospacedDigit()
                Button {
                    downloadBatch.cancel()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel Download")
                .help("Cancel Download")
            } else if deletionBatch.phase == .running {
                Text("Deleting \(deletionBatch.progress.completedCount) of \(deletionBatch.progress.totalCount)")
                    .monospacedDigit()
                Button("Stop") { deletionBatch.stop() }
                    .buttonStyle(.plain)
                    .help("Stop after the current request finishes")
            } else {
                Text(selectionText)
                Button {
                    guard !operationRunning, !actionPending else { return }
                    model.clearSelection()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .disabled(operationRunning || actionPending)
                .accessibilityLabel("Clear Asset selection")
                .help("Clear selection")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .fixedSize()
    }

    /// Separate action surface for selection-wide actions. Keep this panel
    /// independent so additional actions can be added without crowding the
    /// selection status.
    @ViewBuilder
    private var selectionActions: some View {
        if model.source == .trash {
            trashSelectionActions
        } else {
            libraryActions
        }
    }

    private var trashSelectionActions: some View {
        HStack(spacing: 8) {
            Button {
                apply(.restore, to: model.selectedAssets)
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(.plain)
            .disabled(!canManageTrash)
            .accessibilityLabel("Restore selected Assets")
            .help("Restore selected Assets")
            Button {
                permanentDeletion = model.selectedAssets
            } label: {
                Image(systemName: "trash.slash")
            }
            .buttonStyle(.plain)
            .disabled(!canManageTrash)
            .accessibilityLabel("Delete selected Assets permanently")
            .help("Delete selected Assets permanently")
        }
        .confirmationDialog("Delete permanently?", isPresented: Binding(
            get: { permanentDeletion != nil }, set: { if !$0 { permanentDeletion = nil } })) {
            Button("Delete Permanently", role: .destructive) {
                if let assets = permanentDeletion { apply(.deletePermanently, to: assets) }
                permanentDeletion = nil
            }
        } message: {
            let count = permanentDeletion?.count ?? 0
            Text("\(count) \(count == 1 ? "Asset is" : "Assets are") deleted for good. This can't be undone.")
        }
    }

    private var addToAlbumMenu: some View {
        Menu {
            Button("New Album…") {
                newAlbumName = ""
                newAlbumAssets = model.selectedAssets
            }
            if !albumChoices.isEmpty { Divider() }
            ForEach(albumChoices) { album in
                Button(album.albumName) { addToAlbum(album.id, model.selectedAssets) }
            }
        } label: {
            Image(systemName: "rectangle.stack.badge.plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(operationRunning || actionPending)
        .accessibilityLabel("Add selected Assets to an album")
        .help("Add to Album")
        .task {
            albumChoices = (try? await loader.client?.albums())?
                .sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending } ?? []
        }
        .alert("New Album", isPresented: Binding(
            get: { newAlbumAssets != nil }, set: { if !$0 { newAlbumAssets = nil } })) {
            TextField("Album name", text: $newAlbumName)
            Button("Create") {
                if let assets = newAlbumAssets { createAlbum(named: newAlbumName, with: assets) }
                newAlbumAssets = nil
            }
            .disabled(newAlbumName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) { newAlbumAssets = nil }
        }
    }

    private var tagMenu: some View {
        Menu {
            Button("New Tag…") {
                newTagName = ""
                newTagAssets = model.selectedAssets
            }
            if !tagChoices.isEmpty { Divider() }
            ForEach(tagChoices) { tag in
                Button(tag.value) { tagAssets(model.selectedAssets, path: nil, tagID: tag.id) }
            }
        } label: {
            Image(systemName: "tag")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(operationRunning || actionPending)
        .accessibilityLabel("Tag the selected Assets")
        .help("Tag")
        .task {
            tagChoices = (try? await loader.client?.tags())?
                .sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending } ?? []
        }
        .alert("New Tag", isPresented: Binding(
            get: { newTagAssets != nil }, set: { if !$0 { newTagAssets = nil } })) {
            TextField("Name, or Parent/Child", text: $newTagName)
            Button("Tag") {
                if let assets = newTagAssets {
                    tagAssets(assets, path: TagNode.normalizedPath(newTagName), tagID: nil)
                }
                newTagAssets = nil
            }
            .disabled(TagNode.normalizedPath(newTagName).isEmpty)
            Button("Cancel", role: .cancel) { newTagAssets = nil }
        }
    }

    /// Puts an existing tag (`tagID`) or a new one at `path` on the Assets.
    private func tagAssets(_ assets: [ImmichAsset], path: String?, tagID: String?) {
        guard !operationRunning, !actionPending, let client = loader.client, !assets.isEmpty else { return }
        let ids = assets.map(\.id)
        actionPending = true
        Task {
            defer { actionPending = false }
            do {
                let id: String
                if let tagID {
                    id = tagID
                } else if let path, !path.isEmpty {
                    id = try await client.upsertTag(path: path).id
                } else {
                    return
                }
                try await client.tagAssets(ids: ids, tagID: id)
                model.clearSelection()
            } catch {
                updateError = "Couldn't tag the selection: \(error.localizedDescription)"
            }
        }
    }

    private func addToAlbum(_ albumID: String, _ assets: [ImmichAsset]) {
        runAlbumAction { try await $0.addAssets(ids: assets.map(\.id), toAlbum: albumID) }
    }

    private func createAlbum(named name: String, with assets: [ImmichAsset]) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        runAlbumAction { _ = try await $0.createAlbum(name: name, assetIDs: assets.map(\.id)) }
    }

    /// Adding to an album leaves the current list as it is, so only the selection ends.
    private func runAlbumAction(_ action: @escaping (ImmichClient) async throws -> Void) {
        guard !operationRunning, !actionPending, let client = loader.client else { return }
        actionPending = true
        Task {
            defer { actionPending = false }
            do {
                try await action(client)
                model.clearSelection()
            } catch {
                updateError = "Couldn't change the album: \(error.localizedDescription)"
            }
        }
    }

    private var libraryActions: some View {
        let selected = model.selectedAssets
        let allFavorite = !selected.isEmpty && selected.allSatisfy { $0.isFavorite == true }
        let unarchive = model.source == .archive
        let updateHelpSuffix = model.canUpdateAssets == false
            ? " (needs the API key's asset.update permission)" : ""
        return HStack(spacing: 8) {
            Button {
                apply(.favorite(!allFavorite), to: selected)
            } label: {
                Image(systemName: allFavorite ? "heart.slash" : "heart")
            }
            .buttonStyle(.plain)
            .disabled(!canUpdateAssets)
            .accessibilityLabel(allFavorite ? "Unfavorite selected Assets" : "Favorite selected Assets")
            .help((allFavorite ? "Remove selected Assets from Favorites" : "Add selected Assets to Favorites")
                  + updateHelpSuffix)
            Button {
                apply(.archive(!unarchive), to: selected)
            } label: {
                Image(systemName: unarchive ? "archivebox.fill" : "archivebox")
            }
            .buttonStyle(.plain)
            .disabled(!canUpdateAssets)
            .accessibilityLabel(unarchive ? "Unarchive selected Assets" : "Archive selected Assets")
            .help((unarchive ? "Unarchive selected Assets" : "Archive selected Assets") + updateHelpSuffix)
            addToAlbumMenu
            tagMenu
            Button {
                if let session = lockedSession.client {
                    apply(.moveToLocked(session: session), to: selected)
                }
            } label: {
                Image(systemName: "lock")
            }
            .buttonStyle(.plain)
            .disabled(lockedSession.client == nil)
            .accessibilityLabel("Move selected Assets to the Locked Folder")
            .help(lockedSession.client == nil
                  ? "Open and unlock the Locked Folder to move Assets into it"
                  : "Move selected Assets to the Locked Folder")
            Button {
                shareRequest = ShareRequest(target: .assets(ids: selected.map(\.id)),
                                            subject: selected.count == 1 ? selected[0].originalFileName : "\(selected.count) photos")
            } label: {
                Image(systemName: "link")
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty || operationRunning || actionPending)
            .accessibilityLabel("Share a link to the selected Assets")
            .help("Share Link")
            describeButton(selected, updateHelpSuffix: updateHelpSuffix)
            if case .tag(let tagID) = model.source {
                Button {
                    apply(.removeTag(id: tagID), to: selected)
                } label: {
                    Image(systemName: "tag.slash")
                }
                .buttonStyle(.plain)
                .disabled(operationRunning || actionPending)
                .accessibilityLabel("Remove this tag from the selected Assets")
                .help("Remove Tag")
            }
            if case .album(let albumID) = model.source {
                Button {
                    apply(.removeFromAlbum(id: albumID), to: selected)
                } label: {
                    Image(systemName: "rectangle.stack.badge.minus")
                }
                .buttonStyle(.plain)
                .disabled(operationRunning || actionPending)
                .accessibilityLabel("Remove selected Assets from this album")
                .help("Remove from Album")
            }
            Button {
                startCopy(assets: model.selectedAssets)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.plain)
            .disabled(!operationsIdle || actionPending)
            .accessibilityLabel("Copy selected Assets")
            .help("Copy selected Assets")
            Button {
                chooseDestinationAndStart(assets: model.selectedAssets)
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.plain)
            .disabled(!operationsIdle || actionPending)
            .accessibilityLabel("Download selected Assets")
            .help("Download selected Assets")
            if deletionBatch.allowDeletions {
                Button {
                    confirmDeletion(assets: model.selectedAssets)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .disabled(!operationsIdle || !deletionBatch.canDelete || actionPending)
                .accessibilityLabel("Delete selected Assets")
                .help(deletionBatch.permission == .missing
                      ? "Delete is disabled: this API key needs asset.delete permission. See Settings."
                      : "Delete selected Assets from the Immich library")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
        .fixedSize()
    }

    /// Hidden before macOS 27, whose on-device model is the first to read images.
    @ViewBuilder
    private func describeButton(_ selected: [ImmichAsset], updateHelpSuffix: String) -> some View {
        let status = OnDeviceCaptioner.status
        if status != .unsupportedOS {
            Button {
                startCaptioning(selected)
            } label: {
                Image(systemName: "text.below.photo")
            }
            .buttonStyle(.plain)
            .disabled(status != .available || !canUpdateAssets || !operationsIdle)
            .accessibilityLabel("Describe selected Assets with Apple Intelligence")
            .help(describeHelp(status) + updateHelpSuffix)
        }
    }

    private func describeHelp(_ status: OnDeviceCaptioner.Status) -> String {
        if case .unavailable(let reason) = status { return "Describe with Apple Intelligence: \(reason)" }
        return "Describe with Apple Intelligence (skips Assets that already have a description)"
    }

    private func startCaptioning(_ assets: [ImmichAsset]) {
        guard canUpdateAssets, operationsIdle else { return }
        if captionBatch.start(assets: assets) { model.clearSelection() }
    }

    @ViewBuilder
    private var captionResultBanner: some View {
        if captionBatch.hasResult {
            VStack(alignment: .leading, spacing: 8) {
                Text(captionBatch.summary).font(.headline)
                if !captionBatch.failures.isEmpty {
                    resultSection(title: "Failed") {
                        ForEach(captionBatch.failures) { failure in
                            Text("\(failure.fileName): \(failure.message)")
                        }
                    }
                }
                Button("Dismiss") { captionBatch.dismissResult() }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(12)
        }
    }

    private var canUpdateAssets: Bool {
        model.canUpdateAssets != false && !operationRunning && !actionPending
    }

    /// Favorite or archive Assets. The change shows at once and rolls back if
    /// Immich refuses it. When the shown Asset leaves the list (archived from the
    /// timeline, say), the viewer moves on to the next one, as on the web.
    private func apply(_ change: GalleryViewModel.AssetChange, to assets: [ImmichAsset]) {
        switch change {
        case .restore, .deletePermanently: guard canManageTrash else { return }
        case .removeFromAlbum, .removeTag, .moveToLocked: guard !operationRunning, !actionPending else { return }
        case .favorite, .archive: guard canUpdateAssets else { return }
        }
        guard !assets.isEmpty else { return }
        let ids = assets.map(\.id)
        let changed = Set(ids)
        var successor: String?
        if let current = selectedAssetID, changed.contains(current),
           GalleryViewModel.removes(change, from: model.source),
           let index = model.assets.firstIndex(where: { $0.id == current }) {
            successor = (model.assets[(index + 1)...].first { !changed.contains($0.id) }
                ?? model.assets[..<index].last { !changed.contains($0.id) })?.id
        }
        // Grid actions act on the selection and end it, as on the web.
        let fromGrid = selectedAssetID == nil
        actionPending = true
        Task {
            defer { actionPending = false }
            do {
                try await model.apply(change, to: ids)
                if let successor { selectedAssetID = successor }
                if fromGrid { model.clearSelection() }
            } catch {
                updateError = error.localizedDescription
            }
        }
    }

    private var selectionText: String {
        let noun = model.selectionCount == 1 ? "Asset" : "Assets"
        return "\(model.selectionCount) \(noun) selected"
    }

    private var downloadProgressText: String {
        let progress = downloadBatch.progress
        let current = progress.currentFileName == nil
            ? progress.completedCount
            : min(progress.completedCount + 1, progress.totalCount)
        return "Downloading \(current) of \(progress.totalCount)"
    }

    private var operationRunning: Bool {
        copyBatch.isRunning || captionBatch.isRunning || downloadBatch.phase == .running || deletionBatch.phase == .running || uploadBatch.isRunning
    }

    private var operationsIdle: Bool {
        canStartOperation() && !copyBatch.isRunning && !captionBatch.isRunning && downloadBatch.phase == .idle && deletionBatch.phase == .idle && !uploadBatch.isRunning
    }

    @ViewBuilder
    private var copyResultBanner: some View {
        if let result = copyBatch.result {
            HStack(alignment: .top, spacing: 12) {
                Text(result)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Button("Dismiss") { copyBatch.dismissResult() }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(12)
        }
    }

    @ViewBuilder
    private var uploadResultBanner: some View {
        if uploadBatch.hasResult {
            VStack(alignment: .leading, spacing: 8) {
                Text(uploadBatch.summary).font(.headline)
                if !uploadBatch.failures.isEmpty {
                    resultSection(title: "Failed files") {
                        ForEach(uploadBatch.failures) { failure in
                            Text("\(failure.filename): \(failure.message)")
                        }
                    }
                }
                HStack {
                    Button("Retry Failed Files") {
                        guard operationsIdle, !actionPending else { return }
                        uploadBatch.retryFailures()
                    }
                    .disabled(!uploadBatch.canRetry || !operationsIdle || actionPending)
                    Button("Dismiss") { uploadBatch.dismissResult() }
                }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(12)
            .task(id: uploadBatch.revision) {
                guard uploadBatch.failures.isEmpty, !uploadBatch.wasCancelled else { return }
                do {
                    try await Task.sleep(for: .seconds(2))
                    try Task.checkCancellation()
                    guard uploadBatch.hasResult, !uploadBatch.isRunning,
                          uploadBatch.failures.isEmpty, !uploadBatch.wasCancelled else { return }
                    uploadBatch.dismissResult()
                } catch {}
            }
        }
    }

    @ViewBuilder
    private var downloadResultBanner: some View {
        if let result = downloadBatch.result {
            ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(result.isFullSuccess
                     ? "Download complete"
                     : result.cancelled ? "Download cancelled" : "Download finished")
                    .font(.headline)
                    .padding(.trailing, 28)
                Text(resultSummary(result))
                if !result.failures.isEmpty {
                    resultSection(title: "Failed Assets") {
                        ForEach(result.failures) { failure in
                            Text("\(failure.originalFileName): \(failure.message)")
                        }
                    }
                }
                if !result.unfinished.isEmpty {
                    resultSection(title: "Unfinished Assets (retained for retry)") {
                        ForEach(result.unfinished) { asset in
                            Text("\(asset.originalFileName): Not downloaded")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 620, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 8)
            .overlay(alignment: .topTrailing) {
                Button(action: dismissDownloadResult) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss download result")
                .help("Dismiss download result")
                .padding(14)
            }
            .padding(12)
            .task {
                do {
                    try await Task.sleep(for: .seconds(5))
                    try Task.checkCancellation()
                    guard downloadBatch.result == result else { return }
                    dismissDownloadResult()
                } catch {}
            }
        }
    }

    @ViewBuilder
    private var deletionResultBanner: some View {
        if let result = deletionBatch.result {
            ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(result.isFullSuccess ? "Deletion complete"
                     : result.stopped ? "Deletion stopped" : "Deletion finished")
                    .font(.headline)
                    .padding(.trailing, 28)
                Text("\(result.successfulAssetIDs.count) deleted, \(result.failures.count) failed, \(result.unfinished.count) not attempted, \(result.uncertain.count) uncertain.")
                if let message = result.message {
                    Text(message).font(.callout)
                }
                if !result.successfulAssetIDs.isEmpty {
                    Text("Server deletion is confirmed. Finder updates may still be pending; downloaded copies are not removed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !result.failures.isEmpty {
                    resultSection(title: "Failed Assets (retained for retry)") {
                        ForEach(result.failures) { failure in
                            Text("\(failure.originalFileName): \(failure.message)")
                        }
                    }
                }
                if !result.unfinished.isEmpty {
                    resultSection(title: "Not attempted (retained for retry)") {
                        ForEach(result.unfinished) { asset in
                            Text(asset.originalFileName)
                        }
                    }
                }
                if !result.uncertain.isEmpty {
                    resultSection(title: "Uncertain outcomes — check Immich before trying again") {
                        ForEach(result.uncertain) { failure in
                            Text("\(failure.originalFileName): \(failure.message)")
                        }
                    }
                    Text("These Assets are not selected for retry. The server may already have deleted them.")
                        .font(.caption)
                }
                if deletionBatch.batchConnectionID != model.connectionID {
                    Text("This result belongs to another server or API key. Reconnect to that connection to retry.")
                        .font(.caption)
                } else if !result.retryableAssetIDs.isEmpty {
                    Text("Failed and not-attempted Assets stay selected as their pages load. Load them all to retry this result, or dismiss it to act on a smaller selection. Retry always asks for a new confirmation.")
                        .font(.caption)
                }
                    if deletionBatch.allowDeletions,
                       deletionBatch.batchConnectionID == model.connectionID,
                       !result.retryableAssetIDs.isEmpty {
                        let retryIDs = Set(result.retryableAssetIDs)
                        let retryAssets = model.assets.filter { retryIDs.contains($0.id) }
                        Button("Retry \(retryIDs.count) Assets…") {
                            confirmDeletion(assets: retryAssets, retrying: true)
                        }
                        .disabled(retryAssets.count != retryIDs.count || actionPending || operationRunning
                                  || downloadBatch.phase != .idle
                                  || deletionBatch.permission == .missing)
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 620, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 8)
            .overlay(alignment: .topTrailing) {
                Button(action: dismissDeletionResult) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .disabled(actionPending)
                .accessibilityLabel("Dismiss deletion result")
                .help("Dismiss deletion result")
                .padding(14)
            }
            .padding(12)
            .task(id: actionPending) {
                // Keep the retained result alive while a retry confirmation is open.
                guard !actionPending else { return }
                do {
                    try await Task.sleep(for: .seconds(5))
                    try Task.checkCancellation()
                    guard deletionBatch.result == result else { return }
                    dismissDeletionResult()
                } catch {}
            }
        }
    }

    private func dismissDownloadResult() {
        restoreRetryableSelection()
        downloadBatch.consumeResult()
    }

    private func dismissDeletionResult() {
        guard !actionPending else { return }
        restoreRetryableSelection()
        deletionBatch.consumeResult()
    }

    private func resultSummary(_ result: DownloadBatch.BatchResult) -> String {
        var parts = ["\(result.completedCount) completed"]
        if result.failureCount > 0 {
            parts.append("\(result.failureCount) failed")
        }
        if result.unfinishedCount > 0 {
            parts.append("\(result.unfinishedCount) unfinished")
        }
        return parts.joined(separator: ", ") + "."
    }

    private func resultSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 4, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .font(.caption)
        }
    }

    private func jump(toMonth month: String?) {
        guard !operationRunning, !actionPending else { return }
        // A timeline reset replaces the loaded ordering, so detail must close
        // before the old index can become invalid.
        selectedIndex = nil
        Task {
            await model.jump(toMonth: month)
            restoreRetryableSelection()
        }
    }

    private func loadInitialGallery() async {
        // A new server snapshot is authoritative for older confirmed deletions:
        // an Asset restored in Immich must be allowed to appear again.
        appliedDeletionIDs = deletionBatch.batchConnectionID == ImmichClient()?.connectionID
            ? Set(deletionBatch.successfulAssetIDs) : []
        model.setPagingSuspended(operationRunning)
        await model.initialLoad()
        applyConfirmedDeletions()
        restoreRetryableSelection()
        if !operationRunning { model.setPagingSuspended(false) }
    }

    private func restoreRetryableSelection() {
        if downloadBatch.phase == .completed, let result = downloadBatch.result {
            model.removeSelectedAssets(result.successfulAssetIDs)
            model.restoreSelection(for: result.retryableAssetIDs)
        }
        if deletionBatch.phase == .completed,
           deletionBatch.batchConnectionID == model.connectionID,
           let result = deletionBatch.result {
            model.removeSelectedAssets(result.successfulAssetIDs + result.uncertain.map(\.assetID))
            model.restoreSelection(for: result.retryableAssetIDs)
        }
    }

    private func startCopy(assets: [ImmichAsset]) {
        guard operationsIdle, !actionPending, !assets.isEmpty,
              let connectionID = model.connectionID,
              connectionID == ImmichClient()?.connectionID else { return }
        copyBatch.start(assets: assets)
    }

    private func chooseDestinationAndStart(assets: [ImmichAsset]) {
        guard operationsIdle, !actionPending, !assets.isEmpty,
              let connectionID = model.connectionID,
              connectionID == ImmichClient()?.connectionID else { return }
        actionPending = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Download"
        panel.message = assets.count == 1
            ? "Choose a destination folder for this Asset."
            : "Choose a destination folder for the selected Assets."
        let optionsModel = ExportOptionsModel()
        panel.accessoryView = ExportOptionsView.accessory(for: optionsModel)
        panel.isAccessoryViewDisclosed = true
        panel.begin { response in
            let destination = response == .OK ? panel.url : nil
            Task { @MainActor in
                actionPending = false
                guard isVisible, operationsIdle, !actionPending,
                      connectionID == ImmichClient()?.connectionID,
                      let destination else { return }
                optionsModel.options.save()
                _ = downloadBatch.start(assets: assets, destination: destination,
                                        options: optionsModel.options)
            }
        }
    }

    private func applyConfirmedDeletions() {
        guard model.connectionID == deletionBatch.batchConnectionID else { return }
        let newIDs = deletionBatch.successfulAssetIDs.filter {
            !appliedDeletionIDs.contains($0)
        }
        guard !newIDs.isEmpty else { return }
        // Detail navigation uses indices, so close before mutating the ordering.
        selectedIndex = nil
        loader.invalidate(assetIDs: newIDs)
        appliedDeletionIDs.formUnion(newIDs)
        model.removeConfirmedAssets(newIDs)
        if !operationRunning { model.setPagingSuspended(false) }
    }

    private func confirmDeletion(assets: [ImmichAsset], retrying: Bool = false) {
        guard retrying || operationsIdle,
              canStartOperation(), !assets.isEmpty, !actionPending, !operationRunning,
              downloadBatch.phase == .idle,
              deletionBatch.allowDeletions, deletionBatch.permission != .missing,
              retrying ? deletionBatch.phase == .completed : deletionBatch.phase == .idle,
              let connectionID = model.connectionID,
              connectionID == ImmichClient()?.connectionID,
              let window = NSApp.keyWindow else { return }
        let retainedResult = deletionBatch.result
        actionPending = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \(assets.count) \(assets.count == 1 ? "Asset" : "Assets") from Immich?"
        alert.informativeText = "This removes the selected Assets from your entire library and all albums, not just this gallery.\n\n\(trashWarning)\(permissionWarning)\n\nThere is no Undo in Immich Desktop."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete \(assets.count) \(assets.count == 1 ? "Asset" : "Assets")")
            .hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                actionPending = false
                guard canStartOperation(), response == .alertSecondButtonReturn, isVisible,
                      !operationRunning, downloadBatch.phase == .idle,
                      deletionBatch.allowDeletions, deletionBatch.permission != .missing,
                      connectionID == ImmichClient()?.connectionID,
                      connectionID == model.connectionID else { return }
                if retrying {
                    guard deletionBatch.phase == .completed,
                          deletionBatch.result == retainedResult,
                          deletionBatch.batchConnectionID == connectionID else { return }
                    deletionBatch.consumeResult()
                }
                guard operationsIdle, !actionPending else { return }
                appliedDeletionIDs = []
                _ = deletionBatch.start(assets: assets)
            }
        }
    }

    private var permissionWarning: String {
        if case .unknown = deletionBatch.permission {
            return "\n\nThe API key's deletion permission could not be verified. You explicitly enabled deletion attempts in Settings."
        }
        return ""
    }

    private var trashWarning: String {
        switch deletionBatch.trashPolicy {
        case .enabled(let days):
            if let days {
                return "Immich reports that trash is enabled with a \(days)-day retention period. The server controls recovery and may empty trash sooner."
            }
            return "Immich reports that trash is enabled. Retention and recovery are controlled by the server."
        case .disabled:
            return "Immich reports that trash is disabled. Deletion may be permanent."
        case .unknown:
            return "The server's trash policy could not be verified. Deletion may be permanent."
        }
    }

    private func dayHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)
    }
}

/// One grid tile, sized by its justified row: async thumbnail, video badge, detail tap target, and a
/// hover-revealed Asset selection control.
private struct GalleryCell: View {
    let asset: ImmichAsset
    let loader: ThumbnailLoader
    let isSelected: Bool
    let isFocused: Bool
    let selectionDisabled: Bool
    let onToggleSelection: (Bool) -> Void
    let onOpen: () -> Void

    @State private var image: NSImage?
    @State private var isHovering = false
    private var selectionSymbol: String {
        isSelected ? "checkmark.circle.fill" : "circle"
    }
    private var selectionAccessibilityLabel: String {
        isSelected ? "Deselect \(asset.originalFileName)" : "Select \(asset.originalFileName)"
    }

    private var selectionButton: some View {
        Button {
            onToggleSelection(NSEvent.modifierFlags.contains(.shift))
        } label: {
            Image(systemName: selectionSymbol)
                .font(.title2)
                .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                .shadow(radius: 2)
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .opacity(isSelected || isHovering ? 1 : 0)
        .allowsHitTesting(!selectionDisabled && (isSelected || isHovering))
        .disabled(selectionDisabled)
        .accessibilityLabel(selectionAccessibilityLabel)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .help(isSelected ? "Deselect Asset" : "Select Asset")
    }

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if asset.type == "VIDEO" {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(5)
                }
            }
            .overlay(alignment: .topLeading) {
                selectionButton
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : .clear, lineWidth: 3)
                    .padding(1)
            }
            .overlay {
                if isFocused && !isSelected {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.accentColor.opacity(0.7), lineWidth: 2)
                        .padding(1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }
            .onHover { isHovering = $0 }
            .task(id: asset.id) {
                var delay = 1
                while image == nil && !Task.isCancelled {
                    do {
                        image = try await loader.image(for: asset.id)
                    } catch is CancellationError {
                        return
                    } catch {
                        // Newly uploaded originals can appear before Immich has
                        // generated their thumbnails. Keep visible tiles live.
                        guard let error = error as? URLError,
                              [.cannotDecodeContentData, .badServerResponse, .resourceUnavailable]
                                .contains(error.code) else { return }
                        do { try await Task.sleep(for: .seconds(delay)) }
                        catch { return }
                        delay = min(delay * 2, 30)
                    }
                }
            }
    }
}

/// Handles the gallery's asynchronous copy without asking SwiftUI to publish
/// an immediate item-provider payload that could replace the existing clipboard.
/// The gallery window is created by AppKit, which does not pick up SwiftUI's
/// navigation title; mirror it onto the window so Mission Control and the
/// Window menu name the current section.
private struct WindowTitleSetter: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { view.window?.title = title }
    }
}

private struct GalleryKeyHandler: NSViewRepresentable {
    enum GridKey { case move(GridNavigation.Direction), open, clear }

    let onCopy: () -> Void
    /// Returns whether the key was used; `listHasFocus` is true while a list such
    /// as the sidebar holds keyboard focus.
    let onGridKey: (GridKey, _ listHasFocus: Bool) -> Bool

    func makeNSView(context: Context) -> CommandView {
        let view = CommandView()
        view.onCopy = onCopy
        view.onGridKey = onGridKey
        view.installMonitor()
        return view
    }

    func updateNSView(_ view: CommandView, context: Context) {
        view.onCopy = onCopy
        view.onGridKey = onGridKey
    }

    static func dismantleNSView(_ view: CommandView, coordinator: ()) {
        view.removeMonitor()
    }

    final class CommandView: NSView {
        var onCopy: (() -> Void)?
        var onGridKey: ((GridKey, Bool) -> Bool)?
        private var monitor: Any?

        private static let gridKeys: [UInt16: GridKey] = [
            123: .move(.left), 124: .move(.right), 125: .move(.down), 126: .move(.up),
            49: .open, 36: .open, 76: .open, 53: .clear,
        ]

        func installMonitor() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window,
                      event.window === window, window.isKeyWindow,
                      !(window.firstResponder is NSTextView) else { return event }
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    .subtracting([.capsLock, .numericPad, .function])
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
                    self.onCopy?()
                    return nil
                }
                guard modifiers.isEmpty, let key = Self.gridKeys[event.keyCode] else { return event }
                return self.onGridKey?(key, window.firstResponder is NSTableView) == true ? nil : event
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// An Asset to show when the gallery is next ready, e.g. from a Spotlight result.
@MainActor
enum GalleryOpenRequest {
    static var pendingAssetID: String?
    static let notification = Notification.Name("ImmichDesktop.GalleryOpenRequest")
}
