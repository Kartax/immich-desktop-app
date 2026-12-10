import SwiftUI

struct PhotosMigrationView: View {
    let migration: PhotosMigration

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Move Photos Library to Immich").font(.title2.bold())
            Text("Copies the originals of your Apple Photos library to Immich in small batches, then restores favorites and albums. Nothing is deleted from Photos, and you can pause or quit at any time and continue later.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = migration.errorMessage {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            content
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 420)
        .task { if migration.isAuthorized, migration.phase == .idle { await migration.load() } }
    }

    @ViewBuilder private var content: some View {
        if !migration.isAuthorized {
            authorizationView
        } else {
            switch migration.phase {
            case .idle, .loading:
                HStack { ProgressView().controlSize(.small); Text("Reading your Photos library…") }
            case .ready:
                readyView
            case .running, .finalizing:
                runningView
            case .finished:
                finishedView
            }
        }
    }

    private var authorizationView: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch migration.authorization {
            case .denied, .restricted:
                Text("Photos access is turned off for Immich Desktop. Allow it in System Settings → Privacy & Security → Photos, then reopen this window.")
                Button("Open System Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
                        NSWorkspace.shared.open(url)
                    }
                }
            default:
                Text("Immich Desktop needs permission to read your Photos library.")
                Button("Allow Access to Photos") { Task { await migration.requestAccess() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var readyView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let snapshot = migration.snapshot {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    GridRow { Text("Photos"); Text("\(snapshot.photoCount)").monospacedDigit() }
                    GridRow { Text("Videos"); Text("\(snapshot.videoCount)").monospacedDigit() }
                    GridRow { Text("Albums"); Text("\(snapshot.albums.count)").monospacedDigit() }
                    GridRow { Text("Favorites"); Text("\(snapshot.favoriteCount)").monospacedDigit() }
                }
                if migration.authorization == .limited {
                    Text("Photos access is limited, so only the items you shared with this app are counted.")
                        .font(.callout).foregroundStyle(.orange)
                }
                if migration.hasProgress {
                    Text("\(migration.migratedCount) of \(migration.totalCount) already moved.")
                }
            }
            ForEach(migration.missingPermissionNotes, id: \.self) { note in
                Text(note).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if !migration.notices.isEmpty { noticesView }
            if !migration.failures.isEmpty { failuresView }
            Text("Live Photos upload their still and their video; Immich links them itself. Edits made in Photos are not applied: originals are moved.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(migration.hasProgress ? "Continue Moving" : "Start Moving") { migration.start() }
                .keyboardShortcut(.defaultAction)
                .disabled(!migration.canUpload || (migration.snapshot?.assets.isEmpty ?? true))
        }
    }

    private var runningView: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProgressView(value: migration.fractionCompleted)
            Text(migration.phase == .finalizing
                 ? "Restoring favorites and albums…"
                 : "\(migration.migratedCount) of \(migration.totalCount) moved")
            if let current = migration.currentName, migration.phase == .running {
                Text(current).font(.callout).foregroundStyle(.secondary)
            }
            if !migration.failures.isEmpty {
                Text("\(migration.failures.count) failed so far").foregroundStyle(.orange)
            }
            Button(migration.pauseRequested ? "Pausing…" : "Pause") { migration.pause() }
                .disabled(migration.pauseRequested)
        }
    }

    private var finishedView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(migration.migratedCount) of \(migration.totalCount) moved, \(migration.failures.count) failed.")
                .font(.headline)
            if !migration.notices.isEmpty { noticesView }
            if !migration.failures.isEmpty {
                failuresView
                Button("Retry Failed Items") { Task { await migration.load(); migration.start() } }
            }
            Button("Check Again") { Task { await migration.load() } }
        }
    }

    private var noticesView: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(migration.notices, id: \.self) { Text($0).font(.callout).foregroundStyle(.orange) }
        }
    }

    private var failuresView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Failures").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(migration.failures, id: \.id) { Text($0.message).font(.callout).textSelection(.enabled) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
        }
    }
}
