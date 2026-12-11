import AppKit
import SwiftUI

/// Immich's Locked Folder: sign in, enter the PIN, then a grid of the locked Assets
/// that can be moved back to the timeline. Its images are fetched without the shared
/// thumbnail disk cache, so nothing locked is kept on disk.
struct LockedFolderView: View {
    let session: LockedSession

    @State private var email = ""
    @State private var password = ""
    @State private var pinCode = ""
    @State private var assets: [ImmichAsset] = []
    @State private var nextPage: Int? = 1
    @State private var loading = false
    @State private var selection = Set<String>()
    @State private var previewed: ImmichAsset?
    @State private var images = LockedImages()

    var body: some View {
        Group {
            switch session.state {
            case .checking:
                ProgressView()
            case .signedOut:
                signInForm
            case .noPIN:
                ContentUnavailableView {
                    Label("No PIN Set", systemImage: "lock.slash")
                } description: {
                    Text("Set a PIN for the Locked Folder in Immich's web app (Account Settings, PIN Code), then try again.")
                } actions: {
                    Button("Try Again") { Task { await session.signOut() } }
                }
            case .needsPIN:
                pinForm
            case .unlocked:
                unlocked
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await session.start() }
        .onChange(of: session.state) { _, state in
            if state != .unlocked { reset() }
        }
    }

    private var signInForm: some View {
        Form {
            Section {
                TextField("Email", text: $email)
                    .textContentType(.username)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .onSubmit(signIn)
            } header: {
                Text("Sign in to Immich")
            } footer: {
                Text("Immich opens the Locked Folder only to a signed-in session, not to API keys. The password is used once to sign in and is not stored.")
                    .foregroundStyle(.secondary)
            }
            failure
            Button("Sign In", action: signIn)
                .keyboardShortcut(.defaultAction)
                .disabled(email.isEmpty || password.isEmpty || session.isWorking)
        }
        .formStyle(.grouped)
        .frame(maxWidth: 420)
    }

    private var pinForm: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("Enter your PIN to open the Locked Folder").font(.headline)
            SecureField("PIN", text: $pinCode)
                .frame(width: 160)
                .multilineTextAlignment(.center)
                .onSubmit(unlock)
            failure
            HStack {
                Button("Sign Out") { Task { await session.signOut() } }
                Button("Unlock", action: unlock)
                    .keyboardShortcut(.defaultAction)
                    .disabled(pinCode.isEmpty || session.isWorking)
            }
        }
    }

    @ViewBuilder
    private var failure: some View {
        if let error = session.error {
            Text(error).foregroundStyle(.red)
        }
    }

    private var unlocked: some View {
        VStack(spacing: 0) {
            HStack {
                Text(assets.count == 1 ? "1 item" : "\(assets.count)\(nextPage == nil ? "" : "+") items")
                    .foregroundStyle(.secondary)
                failure
                Spacer()
                Button("Move Out of Locked Folder") { moveOut() }
                    .disabled(selection.isEmpty)
                    .help("Move the selected Assets back to the timeline")
                Button {
                    Task { await session.signOut() }
                } label: {
                    Label("Lock", systemImage: "lock")
                }
                .help("Lock the folder and sign out")
            }
            .padding(10)
            Divider()
            if assets.isEmpty && nextPage == nil {
                ContentUnavailableView("Locked Folder Is Empty", systemImage: "lock",
                                       description: Text("Select photos elsewhere in the gallery and click the lock button to move them here."))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 4)], spacing: 4) {
                        ForEach(assets) { asset in
                            tile(asset)
                                .onAppear { if asset.id == assets.last?.id { loadMore() } }
                        }
                    }
                    .padding(4)
                }
            }
        }
        .task { loadMore() }
        .sheet(item: $previewed) { asset in
            LockedPreview(asset: asset, images: images, client: session.client)
        }
    }

    private func tile(_ asset: ImmichAsset) -> some View {
        let selected = selection.contains(asset.id)
        return AsyncTileImage { try await images.image(asset.id, size: .thumbnail, client: session.client) }
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topLeading) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(.white, selected ? Color.accentColor : .clear)
                    .shadow(radius: 2)
                    .padding(6)
            }
            .overlay(alignment: .bottomTrailing) {
                if asset.type == "VIDEO" {
                    Image(systemName: "video.fill").foregroundStyle(.white).shadow(radius: 2).padding(6)
                }
            }
            .border(selected ? Color.accentColor : .clear, width: 3)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { previewed = asset }
            .onTapGesture {
                if selected { selection.remove(asset.id) } else { selection.insert(asset.id) }
            }
            .help(asset.originalFileName)
    }

    private func signIn() {
        guard !email.isEmpty, !password.isEmpty else { return }
        Task {
            await session.signIn(email: email, password: password)
            password = ""
        }
    }

    private func unlock() {
        guard !pinCode.isEmpty else { return }
        Task {
            await session.unlock(pinCode: pinCode)
            pinCode = ""
        }
    }

    private func loadMore() {
        guard !loading, let page = nextPage, let client = session.client else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let result = try await client.lockedPage(page: page, size: 200)
                let seen = Set(assets.map(\.id))
                assets += result.assets.filter { !seen.contains($0.id) }
                nextPage = result.nextPage
            } catch {
                await session.handle(error)
            }
        }
    }

    private func moveOut() {
        guard let client = session.client else { return }
        let ids = Array(selection)
        Task {
            do {
                try await client.updateAssets(ids: ids, visibility: "timeline")
                assets.removeAll { ids.contains($0.id) }
                selection = []
            } catch {
                await session.handle(error)
            }
        }
    }

    private func reset() {
        assets = []
        nextPage = 1
        selection = []
        previewed = nil
        images = LockedImages()
    }
}

/// Decoded images of locked Assets, kept in memory only.
@MainActor
final class LockedImages {
    private let cache = NSCache<NSString, NSImage>()
    private static let session = URLSession(configuration: .ephemeral)

    func image(_ id: String, size: ImmichClient.ThumbnailSize, client: ImmichClient?) async throws -> NSImage {
        let key = "\(id)-\(size.rawValue)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let client else { throw URLError(.userAuthenticationRequired) }
        let data = try await client.thumbnail(id: id, size: size, session: Self.session)
        guard let image = NSImage(data: data) else { throw URLError(.cannotDecodeContentData) }
        cache.setObject(image, forKey: key)
        return image
    }
}

private struct LockedPreview: View {
    let asset: ImmichAsset
    let images: LockedImages
    let client: ImmichClient?
    @Environment(\.dismiss) private var dismiss
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 10) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    ProgressView()
                }
            }
            .frame(minWidth: 480, idealWidth: 900, minHeight: 360, idealHeight: 640)
            HStack {
                Text(asset.originalFileName).foregroundStyle(.secondary)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .task { image = try? await images.image(asset.id, size: .preview, client: client) }
    }
}
