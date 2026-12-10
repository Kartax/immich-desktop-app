import SwiftUI

/// Which copies of each duplicate set to keep. Pure, so the choice rules are testable.
enum DuplicateChoice {
    /// The server's suggestion when it has one; otherwise the largest file, then the
    /// most pixels. A favorite is always kept too, so nothing marked by the user is lost.
    static func defaultKeep(_ group: ImmichDuplicateGroup) -> Set<String> {
        let ids = Set(group.assets.map(\.id))
        var keep = Set(group.suggestedKeepAssetIds ?? []).intersection(ids)
        if keep.isEmpty, let best = group.assets.max(by: { rank($0) < rank($1) }) {
            keep.insert(best.id)
        }
        keep.formUnion(group.assets.filter { $0.isFavorite == true }.map(\.id))
        return keep
    }

    /// Every file was captured at the same second: copies of one shot (re-exports,
    /// Takeout or Photos copies), not just similar-looking pictures. Only these are
    /// safe to resolve without looking.
    static func isSameShot(_ group: ImmichDuplicateGroup) -> Bool {
        let moments = group.assets.map { $0.exifInfo?.dateTimeOriginal.map { String($0.prefix(19)) } }
        guard let first = moments.first, let moment = first, moment.count == 19 else { return false }
        return moments.allSatisfy { $0 == moment }
    }

    static func resolution(_ group: ImmichDuplicateGroup, keep: Set<String>) -> ImmichClient.DuplicateResolution? {
        let kept = group.assets.map(\.id).filter(keep.contains)
        guard !kept.isEmpty else { return nil }
        return ImmichClient.DuplicateResolution(duplicateID: group.duplicateId, keep: kept,
                                                trash: group.assets.map(\.id).filter { !keep.contains($0) })
    }

    static func extraCopies(_ groups: [ImmichDuplicateGroup]) -> (count: Int, bytes: Int64) {
        groups.reduce((0, 0)) { total, group in
            let keep = defaultKeep(group)
            let extra = group.assets.filter { !keep.contains($0.id) }
            return (total.0 + extra.count,
                    total.1 + extra.reduce(Int64(0)) { $0 + Int64($1.exifInfo?.fileSizeInByte ?? 0) })
        }
    }

    private static func rank(_ asset: ImmichAsset) -> (Int, Double) {
        let pixels = (asset.width ?? asset.exifInfo?.exifImageWidth ?? 0) * (asset.height ?? asset.exifInfo?.exifImageHeight ?? 0)
        return (asset.exifInfo?.fileSizeInByte ?? 0, pixels)
    }
}

/// Reviews the duplicate sets Immich found: keep the best copy of each and move the
/// rest to the trash, one set at a time or all at once with the suggested choices.
struct DuplicatesView: View {
    let loader: ThumbnailLoader
    let deletionBatch: DeletionBatch

    @State private var groups: [ImmichDuplicateGroup]?
    @State private var keep: [String: Set<String>] = [:]
    @State private var failure: String?
    @State private var working: String?
    @State private var workTask: Task<Void, Never>?
    @State private var confirmAll = false
    @State private var enlarged: ImmichAsset?
    @State private var filter: Filter = .sameShot

    enum Filter: String, CaseIterable, Identifiable {
        case sameShot = "Same Shot", similar = "Similar", all = "All"
        var id: Self { self }
    }

    private func visible(_ groups: [ImmichDuplicateGroup]) -> [ImmichDuplicateGroup] {
        switch filter {
        case .sameShot: groups.filter(DuplicateChoice.isSameShot)
        case .similar: groups.filter { !DuplicateChoice.isSameShot($0) }
        case .all: groups
        }
    }

    private var canChange: Bool { deletionBatch.canDelete && working == nil }

    var body: some View {
        Group {
            if let failure, groups == nil {
                ContentUnavailableView {
                    Label("Couldn't Load Duplicates", systemImage: "exclamationmark.triangle")
                } description: { Text(failure) } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let groups, groups.isEmpty {
                ContentUnavailableView("No Duplicates", systemImage: "checkmark.circle",
                                       description: Text("Immich found no duplicate photos or videos."))
            } else if let groups {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(visible(groups)) { group in
                            row(group)
                            Divider()
                        }
                    }
                    .padding(20)
                }
                .safeAreaInset(edge: .top, spacing: 0) { header(groups) }
            } else {
                ProgressView("Loading Duplicates…")
            }
        }
        .task { await load() }
        .sheet(item: $enlarged) { asset in
            VStack(spacing: 10) {
                AsyncTileImage { try await loader.image(for: asset.id, size: .preview) }
                    .aspectRatio(contentMode: .fit)
                    .frame(minWidth: 500, idealWidth: 800, minHeight: 400, idealHeight: 600)
                Text(asset.originalFileName).font(.headline)
                Button("Close") { enlarged = nil }.keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .confirmationDialog(confirmAllTitle, isPresented: $confirmAll) {
            Button(trashVerb + " Extra Copies", role: .destructive) { resolveAll() }
        } message: {
            Text(confirmAllMessage)
        }
    }

    // MARK: Header

    private func header(_ groups: [ImmichDuplicateGroup]) -> some View {
        let shown = visible(groups)
        let extra = DuplicateChoice.extraCopies(shown)
        return HStack(spacing: 12) {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Same Shot: every file was taken at the same second, so they are copies of one photo. Similar: Immich thinks they look alike; review these one by one.")
            VStack(alignment: .leading, spacing: 2) {
                Text("\(shown.count.formatted()) sets").font(.headline)
                Text("\(extra.count.formatted()) extra copies · \(ByteCountFormatter.string(fromByteCount: extra.bytes, countStyle: .file))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.red).lineLimit(2)
            }
            Spacer()
            if let working {
                ProgressView().controlSize(.small)
                Text(working).font(.callout).foregroundStyle(.secondary)
                Button("Stop") { workTask?.cancel() }
            } else if !deletionBatch.allowDeletions {
                Text("Turn on Allow deletions in Settings to remove copies.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if filter == .sameShot {
                Button("Keep Best Copy in All…") { confirmAll = true }
                    .disabled(!canChange || shown.isEmpty)
                    .help(deletionBatch.permission == .missing
                          ? "This API key needs asset.delete permission."
                          : "Keep the checked copy in every set and move the rest to the trash.")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var trashVerb: String { deletionBatch.trashPolicy == .disabled ? "Delete" : "Trash" }

    private var confirmAllTitle: String {
        let count = DuplicateChoice.extraCopies((groups ?? []).filter(DuplicateChoice.isSameShot)).count
        return "\(trashVerb) \(count.formatted()) extra copies?"
    }

    private var confirmAllMessage: String {
        let keepNote = "Only Same Shot sets are included. In each, the checked copy is kept (Immich's suggestion, plus any favorite)."
        switch deletionBatch.trashPolicy {
        case .disabled:
            return keepNote + " The server's trash is off, so the other copies are deleted permanently. This cannot be undone."
        case .enabled(let days?):
            return keepNote + " The other copies go to the trash, where they can be restored for \(days) days."
        default:
            return keepNote + " The other copies go to the trash, where they can be restored until it is emptied."
        }
    }

    // MARK: Rows

    private func row(_ group: ImmichDuplicateGroup) -> some View {
        let kept = keep[group.id] ?? DuplicateChoice.defaultKeep(group)
        return VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(group.assets) { asset in
                        card(asset, kept: kept.contains(asset.id)) {
                            var next = kept
                            if next.contains(asset.id) { next.remove(asset.id) } else { next.insert(asset.id) }
                            keep[group.id] = next
                        }
                    }
                }
            }
            HStack {
                Text(kept.isEmpty ? "Check at least one copy to keep."
                     : "Keeping \(kept.count) of \(group.assets.count)")
                    .font(.callout).foregroundStyle(kept.isEmpty ? .red : .secondary)
                Spacer()
                Button("Not Duplicates") { dismiss(group) }
                    .disabled(working != nil)
                    .help("Keep every copy and stop showing this set.")
                if deletionBatch.allowDeletions {
                    Button(kept.count == group.assets.count ? "Keep All" : "Keep Checked, \(trashVerb) Others") {
                        resolve(group, keep: kept)
                    }
                    .disabled(!canChange || kept.isEmpty)
                }
            }
        }
    }

    private func card(_ asset: ImmichAsset, kept: Bool, toggle: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            AsyncTileImage { try await loader.image(for: asset.id) }
                .frame(width: 170, height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    Image(systemName: kept ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, kept ? Color.accentColor : Color.black.opacity(0.35))
                        .padding(6)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(kept ? Color.accentColor : .clear, lineWidth: 3)
                }
                .opacity(kept ? 1 : 0.6)
                .onTapGesture(perform: toggle)
                .contextMenu { Button("View Larger") { enlarged = asset } }
            Text(asset.originalFileName).font(.caption).lineLimit(1).truncationMode(.middle)
            Text(details(asset)).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(width: 170)
        .help("Click to keep or discard. Right-click to view larger.")
    }

    private func details(_ asset: ImmichAsset) -> String {
        var parts: [String] = []
        if let w = asset.width ?? asset.exifInfo?.exifImageWidth, let h = asset.height ?? asset.exifInfo?.exifImageHeight {
            parts.append("\(Int(w))×\(Int(h))")
        }
        if let bytes = asset.exifInfo?.fileSizeInByte {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        if let taken = asset.exifInfo?.dateTimeOriginal ?? asset.localDateTime {
            parts.append(String(taken.prefix(10)))
        }
        if asset.isFavorite == true { parts.append("♥︎") }
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    private func load() async {
        failure = nil
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            return
        }
        do {
            groups = try await client.duplicates()
                .filter { $0.assets.count > 1 }
                .sorted { ($0.assets.first?.localDateTime ?? "") > ($1.assets.first?.localDateTime ?? "") }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func remove(_ ids: Set<String>) {
        groups?.removeAll { ids.contains($0.id) }
        for id in ids { keep[id] = nil }
    }

    private func resolve(_ group: ImmichDuplicateGroup, keep kept: Set<String>) {
        guard let client = loader.client, canChange,
              let resolution = DuplicateChoice.resolution(group, keep: kept) else { return }
        run("Resolving…") {
            if resolution.trash.isEmpty {
                try await client.dismissDuplicates(ids: [group.id])
            } else {
                let failed = try await client.resolveDuplicates([resolution])
                guard failed.isEmpty else { throw URLError(.badServerResponse) }
            }
            remove([group.id])
        }
    }

    private func dismiss(_ group: ImmichDuplicateGroup) {
        guard let client = loader.client, working == nil else { return }
        run("Updating…") {
            try await client.dismissDuplicates(ids: [group.id])
            remove([group.id])
        }
    }

    /// Resolves every Same Shot set with its current choice, 100 sets per request, stoppable.
    private func resolveAll() {
        guard let client = loader.client, canChange, let all = groups else { return }
        let resolutions = all.filter(DuplicateChoice.isSameShot).compactMap { group in
            DuplicateChoice.resolution(group, keep: keep[group.id] ?? DuplicateChoice.defaultKeep(group))
        }.filter { !$0.trash.isEmpty }
        run("Resolving 0 of \(resolutions.count.formatted())…") {
            var done = 0
            for start in stride(from: 0, to: resolutions.count, by: 100) {
                try Task.checkCancellation()
                let chunk = Array(resolutions[start..<min(start + 100, resolutions.count)])
                let failed = try await client.resolveDuplicates(chunk)
                remove(Set(chunk.map(\.duplicateID)).subtracting(failed))
                done += chunk.count
                working = "Resolving \(done.formatted()) of \(resolutions.count.formatted())…"
            }
        }
    }

    private func run(_ status: String, _ body: @escaping @MainActor () async throws -> Void) {
        working = status
        failure = nil
        workTask = Task { @MainActor in
            defer { working = nil; workTask = nil }
            do { try await body() } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
