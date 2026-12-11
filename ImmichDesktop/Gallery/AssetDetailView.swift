import SwiftUI
import AVKit

/// Hosts per-Asset Copy/Download/Delete actions for the item on screen, using the
/// same batch lifecycle and gating as the grid's selection actions.
/// Full-window enlarged view over the gallery grid. Photos load the larger
/// `preview` rendition (grid thumb as instant placeholder); videos stream via
/// AVPlayer, falling back to downloading the original if streaming fails.
struct AssetDetailView: View {
    let model: GalleryViewModel
    let loader: ThumbnailLoader
    let index: Int
    let canCopy: Bool
    let canDownload: Bool
    let showDelete: Bool
    let canDelete: Bool
    let deletePermissionMissing: Bool
    /// Favorite and archive need the key's `asset.update` permission and an idle gallery.
    let canUpdate: Bool
    let updatePermissionMissing: Bool
    let onNavigate: (Int) -> Void
    let onCopy: (ImmichAsset) -> Void
    let onDownload: (ImmichAsset) -> Void
    let onDelete: (ImmichAsset) -> Void
    let onChange: (GalleryViewModel.AssetChange, ImmichAsset) -> Void
    /// After a rotation or a date/location edit on the server.
    let onEdited: (ImmichAsset) -> Void
    let externalEditor: ExternalEditor
    /// After an edited copy from another app was added to Immich.
    let onExternalSaved: (ImmichAsset) -> Void
    let onShare: (ImmichAsset) -> Void
    let onClose: () -> Void

    @State private var slideshow = false
    @State private var playingLive = false
    @State private var editing = false
    @State private var editError: String?
    @State private var rotating = false
    @State private var cropping = false
    /// Bumped to reload the image once Immich has rendered an edit.
    @State private var revision = 0

    @State private var image: NSImage?
    @State private var player: AVPlayer?
    @State private var loadFailed = false
    @FocusState private var focused: Bool
    @AppStorage("viewerShowsInfo") private var showsInfo = false

    private var asset: ImmichAsset { model.assets[index] }
    private var isVideo: Bool { asset.type == "VIDEO" }
    private var isFavorite: Bool { asset.isFavorite == true }
    private var isArchived: Bool { asset.visibility == "archive" }
    /// Immich edits stills only, and not Live Photos, GIFs or SVGs.
    private var isEditable: Bool {
        let ext = (asset.originalFileName as NSString).pathExtension.lowercased()
        return asset.type == "IMAGE" && asset.livePhotoVideoId == nil && ext != "gif" && ext != "svg"
    }

    var body: some View {
        HStack(spacing: 0) {
            viewer
            if showsInfo {
                Divider()
                AssetInfoPanel(asset: asset, loader: loader)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.leftArrow) { navigate(-1); return .handled }
        .onKeyPress(.rightArrow) { navigate(1); return .handled }
        .onKeyPress("i") { showsInfo.toggle(); return .handled }
        .onKeyPress("f") {
            if canUpdate { onChange(.favorite(!isFavorite), asset) }
            return .handled
        }
        .onKeyPress("r") {
            if canUpdate && !isVideo { rotate(by: 90) }
            return .handled
        }
        .onKeyPress(.space) {
            // Space toggles the viewer like Quick Look; videos keep it for play/pause.
            guard !isVideo else { return .ignored }
            onClose()
            return .handled
        }
        .onExitCommand { onClose() }
        .onAppear { focused = true }
        .task(id: asset.id) { playingLive = false }
        .task(id: "\(asset.id)#\(revision)") { await load() }
        .task(id: SlideshowStep(id: asset.id, running: slideshow)) {
            guard slideshow else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            if model.assets.indices.contains(index + 1) { navigate(1) } else { slideshow = false }
        }
        .sheet(isPresented: $editing) {
            AssetEditSheet(asset: asset) { date, location in
                editing = false
                save(date: date, location: location)
            } onCancel: { editing = false }
        }
        .sheet(isPresented: $cropping) {
            if let client = loader.client {
                let target = asset
                CropSheet(asset: target, client: client) {
                    cropping = false
                    onEdited(target)
                    Task { await reloadAfterEdit(target) }
                } onCancel: { cropping = false }
            }
        }
        .alert("Couldn't Edit", isPresented: Binding(
            get: { editError != nil }, set: { if !$0 { editError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(editError ?? "")
        }
        .onDisappear { stopPlayback() }
    }

    private var viewer: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            content
        }
        .contextMenu {
            Button {
                onCopy(asset)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .disabled(!canCopy)
        }
        .overlay(alignment: .topLeading) {
            // Opaque dark capsule + white text so the controls stay readable on any
            // photo (materials wash out over bright images).
            Button {
                onClose()
            } label: {
                Label("Back", systemImage: "chevron.left")
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .padding(12)
        }
        .overlay(alignment: .topTrailing) {
            detailActions
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let session = externalEditor.session(for: asset.id) {
                    externalEditBanner(session)
                }
                Text(asset.originalFileName)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
            }
            .padding(10)
        }
    }

    @ViewBuilder private var content: some View {
        if playingLive, let id = asset.livePhotoVideoId, let client = loader.client {
            LivePhotoPlayer(resource: client.videoPlaybackResource(id: id)) { playingLive = false }
        } else if let player {
            PlayerView(player: player)
        } else if let image {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
        } else if loadFailed {
            ContentUnavailableView("Couldn't load this item.",
                                   systemImage: "exclamationmark.triangle")
        } else {
            ProgressView()
        }
    }
    private var updateHelpSuffix: String {
        updatePermissionMissing ? " (needs the API key's asset.update permission)" : ""
    }

    private var detailActions: some View {
        HStack(spacing: 8) {
            Button {
                onChange(.favorite(!isFavorite), asset)
            } label: {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
            }
            .buttonStyle(.plain)
            .disabled(!canUpdate)
            .accessibilityLabel(isFavorite ? "Unfavorite" : "Favorite")
            .help((isFavorite ? "Remove from Favorites (F)" : "Add to Favorites (F)") + updateHelpSuffix)

            Button {
                onChange(.archive(!isArchived), asset)
            } label: {
                Image(systemName: isArchived ? "archivebox.fill" : "archivebox")
            }
            .buttonStyle(.plain)
            .disabled(!canUpdate)
            .accessibilityLabel(isArchived ? "Unarchive" : "Archive")
            .help((isArchived ? "Unarchive" : "Archive") + updateHelpSuffix)

            Button {
                onCopy(asset)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.plain)
            .disabled(!canCopy)
            .accessibilityLabel("Copy \(asset.originalFileName)")
            .help("Copy this Asset")

            Button {
                onDownload(asset)
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.plain)
            .disabled(!canDownload)
            .accessibilityLabel("Download \(asset.originalFileName)")
            .help("Download this Asset")

            Button {
                onShare(asset)
            } label: {
                Image(systemName: "link")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Share Link")
            .help("Share a link to this Asset")

            if showDelete {
                Button {
                    onDelete(asset)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .disabled(!canDelete)
                .accessibilityLabel("Delete \(asset.originalFileName)")
                .help(deletePermissionMissing
                      ? "Delete is disabled: this API key needs asset.delete permission. See Settings."
                      : "Delete this Asset from the Immich library")
            }

            if !isVideo {
                if asset.livePhotoVideoId != nil {
                    Button {
                        playingLive.toggle()
                    } label: {
                        Image(systemName: playingLive ? "livephoto.slash" : "livephoto.play")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play Live Photo")
                    .help("Play Live Photo")
                }
                Button {
                    rotate(by: 270)
                } label: {
                    Image(systemName: "rotate.left")
                }
                .buttonStyle(.plain)
                .disabled(!canUpdate || rotating)
                .accessibilityLabel("Rotate left")
                .help("Rotate left (R rotates right)" + updateHelpSuffix)

                Button {
                    cropping = true
                } label: {
                    Image(systemName: "crop")
                }
                .buttonStyle(.plain)
                .disabled(!canUpdate || !isEditable)
                .accessibilityLabel("Crop")
                .help(isEditable ? "Crop" + updateHelpSuffix : "Immich can't crop Live Photos, GIFs or SVGs")

                editWithMenu
            }

            Button {
                editing = true
            } label: {
                Image(systemName: "calendar.badge.clock")
            }
            .buttonStyle(.plain)
            .disabled(!canUpdate)
            .accessibilityLabel("Adjust date and location")
            .help("Adjust date and location" + updateHelpSuffix)

            Button {
                slideshow.toggle()
            } label: {
                Image(systemName: slideshow ? "pause.fill" : "play.rectangle")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(slideshow ? "Stop slideshow" : "Start slideshow")
            .help(slideshow ? "Stop slideshow" : "Slideshow from here")

            Button {
                showsInfo.toggle()
            } label: {
                Image(systemName: showsInfo ? "info.circle.fill" : "info.circle")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsInfo ? "Hide Info" : "Show Info")
            .help(showsInfo ? "Hide info (I)" : "Show info (I)")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
        .fixedSize()
        .padding(12)
    }


    private var editWithMenu: some View {
        let editors = ExternalEditor.editors(for: asset)
        return Menu {
            ForEach(editors, id: \.self) { app in
                Button {
                    startExternalEdit(in: app)
                } label: {
                    Label {
                        Text(ExternalEditor.displayName(of: app))
                    } icon: {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                    }
                }
            }
            if !editors.isEmpty { Divider() }
            Button("Other App…") { chooseExternalEditor() }
        } label: {
            Image(systemName: "slider.horizontal.below.square.and.square.filled")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(loader.client == nil || externalEditor.session(for: asset.id)?.state == .saving)
        .accessibilityLabel("Edit With")
        .help("Edit a copy in another app; saving adds it over the original in a stack")
    }

    private func externalEditBanner(_ session: ExternalEditor.Session) -> some View {
        HStack(spacing: 10) {
            switch session.state {
            case .downloading:
                ProgressView().controlSize(.small)
                Text("Opening in \(session.appName)…")
            case .editing:
                Text(session.changed
                     ? "Edited in \(session.appName). Add the edited copy to Immich?"
                     : "Editing in \(session.appName). Save there, then come back.")
                Button("Save to Immich") { saveExternalEdit() }
                    .disabled(!session.changed)
                Button("Discard") { externalEditor.discard(assetID: asset.id) }
            case .saving:
                ProgressView().controlSize(.small)
                Text("Adding the edited copy…")
            case .failed(let message):
                Text(message).lineLimit(3)
                Button("OK") { externalEditor.dismissError(assetID: asset.id) }
            }
        }
        .font(.callout)
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .frame(maxWidth: 640)
    }

    private func startExternalEdit(in app: URL) {
        guard let client = loader.client else { return }
        externalEditor.open(asset, in: app, client: client)
    }

    private func chooseExternalEditor() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Edit"
        panel.message = "Choose an app to edit \(asset.originalFileName) in"
        if panel.runModal() == .OK, let app = panel.url { startExternalEdit(in: app) }
    }

    private func saveExternalEdit() {
        guard let client = loader.client else { return }
        let id = asset.id
        Task {
            if let edited = await externalEditor.save(assetID: id, client: client) {
                onExternalSaved(edited)
            }
        }
    }

    private struct SlideshowStep: Hashable { let id: String; let running: Bool }

    private func rotate(by degrees: Int) {
        guard let client = loader.client, !rotating else { return }
        let target = asset
        rotating = true
        Task {
            defer { rotating = false }
            do {
                try await client.rotate(id: target.id, by: degrees)
                onEdited(target)
                await reloadAfterEdit(target)
            } catch {
                editError = "Rotating needs an Immich server with photo editing (v2.5 or later) and the API key's asset.edit.create permission. \(error.localizedDescription)"
            }
        }
    }

    /// Immich renders edited previews in the background; check back a few times.
    private func reloadAfterEdit(_ target: ImmichAsset) async {
        for delay in [1, 3, 6] {
            try? await Task.sleep(for: .seconds(delay))
            loader.invalidate(assetIDs: [target.id])
            if asset.id == target.id { revision += 1 }
        }
    }

    private func save(date: String?, location: (Double, Double)?) {
        guard let client = loader.client else { return }
        let target = asset
        Task {
            do {
                try await client.updateAsset(id: target.id, dateTimeOriginal: date,
                                             latitude: location?.0, longitude: location?.1)
                onEdited(target)
            } catch {
                editError = error.localizedDescription
            }
        }
    }

    private func navigate(_ delta: Int) {
        let target = index + delta
        guard model.assets.indices.contains(target) else { return }
        // Keep paging while stepping through the end of the loaded window.
        model.loadMoreIfNeeded(after: model.assets[target])
        onNavigate(target)
    }

    private func load() async {
        stopPlayback()
        loadFailed = false
        if isVideo {
            image = nil
            await loadVideo()
        } else {
            // Instant (blurry) placeholder from the grid cache, then the preview.
            image = loader.cachedImage(for: asset.id)
            if let preview = try? await loader.image(for: asset.id, size: .preview) {
                image = preview
            } else if image == nil {
                loadFailed = true
            }
        }
    }

    private func loadVideo() async {
        guard let client = loader.client else {
            loadFailed = true
            return
        }
        let resource = client.videoPlaybackResource(id: asset.id)
        let avAsset = AVURLAsset(url: resource.url,
                                 options: ["AVURLAssetHTTPHeaderFieldsKey": resource.headers])
        if (try? await avAsset.load(.isPlayable)) == true {
            player = AVPlayer(playerItem: AVPlayerItem(asset: avAsset))
        } else {
            // Streaming refused (e.g. key scope) or the served container isn't
            // playable (e.g. an original AVI with no server transcode) — fall
            // back to the original file, but only hand AVPlayer something it
            // can actually play; otherwise show the failure state instead of a
            // dead player.
            guard let local = try? await client.downloadOriginal(id: asset.id),
                  (try? await AVURLAsset(url: local).load(.isPlayable)) == true else {
                loadFailed = true
                return
            }
            player = AVPlayer(url: local)
        }
        player?.play()
    }

    private func stopPlayback() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

/// Plays a Live Photo's motion once over the still, then hands back to it.
private struct LivePhotoPlayer: View {
    let resource: (url: URL, headers: [String: String])
    let onFinished: () -> Void
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player { PlayerView(player: player, showsControls: false) } else { ProgressView() }
        }
        .task {
            let item = AVPlayerItem(asset: AVURLAsset(
                url: resource.url, options: ["AVURLAssetHTTPHeaderFieldsKey": resource.headers]))
            let player = AVPlayer(playerItem: item)
            self.player = player
            player.play()
            for await _ in NotificationCenter.default.notifications(
                named: AVPlayerItem.didPlayToEndTimeNotification, object: item) {
                onFinished()
                return
            }
        }
        .onDisappear { player?.pause() }
    }
}

/// Sets an Asset's capture date (kept in its original UTC offset) and location.
private struct AssetEditSheet: View {
    let asset: ImmichAsset
    let onSave: (_ date: String?, _ location: (Double, Double)?) -> Void
    let onCancel: () -> Void

    @State private var date = Date()
    @State private var offsetSeconds = TimeZone.current.secondsFromGMT()
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var originalDate = Date()
    @State private var originalLatitude = ""
    @State private var originalLongitude = ""

    var body: some View {
        Form {
            DatePicker("Date taken", selection: $date)
                .environment(\.timeZone, TimeZone(secondsFromGMT: offsetSeconds) ?? .current)
            LabeledContent("Time zone") { Text(Self.offsetLabel(offsetSeconds)) }
            TextField("Latitude", text: $latitude, prompt: Text("e.g. 39.7392"))
            TextField("Longitude", text: $longitude, prompt: Text("e.g. -104.9903"))
            if !locationValid {
                Text("Enter both coordinates as decimal degrees.").font(.caption).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let changedDate = date != originalDate ? Self.iso(date, offset: offsetSeconds) : nil
                    let changedLocation = (latitude != originalLatitude || longitude != originalLongitude)
                        ? parsedLocation : nil
                    onSave(changedDate, changedLocation)
                }
                .disabled(!locationValid)
            }
        }
        .onAppear(perform: fill)
    }

    private var parsedLocation: (Double, Double)? {
        guard let lat = Double(latitude.trimmingCharacters(in: .whitespaces)),
              let lon = Double(longitude.trimmingCharacters(in: .whitespaces)),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return (lat, lon)
    }

    private var locationValid: Bool {
        (latitude.isEmpty && longitude.isEmpty) || parsedLocation != nil
    }

    private func fill() {
        let exif = asset.exifInfo
        if let raw = exif?.dateTimeOriginal ?? asset.fileCreatedAt, let parsed = Self.parse(raw) {
            date = parsed
        }
        if let local = asset.localDateTime, let utc = (exif?.dateTimeOriginal ?? asset.fileCreatedAt).flatMap(Self.parse),
           let localAsUTC = Self.parse(local) {
            // localDateTime is the wall-clock time written as UTC: the gap is the offset.
            offsetSeconds = Int(localAsUTC.timeIntervalSince(utc).rounded())
        }
        if let lat = exif?.latitude, let lon = exif?.longitude {
            latitude = String(lat)
            longitude = String(lon)
        }
        originalDate = date
        originalLatitude = latitude
        originalLongitude = longitude
    }

    static func parse(_ string: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: string) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: string)
    }

    static func iso(_ date: Date, offset: Int) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: offset)
        return f.string(from: date)
    }

    static func offsetLabel(_ seconds: Int) -> String {
        let sign = seconds < 0 ? "−" : "+"
        let minutes = abs(seconds) / 60
        return String(format: "UTC%@%02d:%02d", sign, minutes / 60, minutes % 60)
    }
}

/// Hosts AVKit's AppKit `AVPlayerView` directly. SwiftUI's `VideoPlayer`
/// (_AVKit_SwiftUI) must not be used here: on macOS 26.5 its first
/// instantiation outside the debugger aborts in the Swift runtime
/// ("failed to demangle superclass"), killing the whole app.
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    var showsControls = true

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = showsControls ? .inline : .none
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        view.player = player
    }
}
