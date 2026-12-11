import SwiftUI

/// What a new share link is for, with the words the sheet uses for it.
struct ShareRequest: Identifiable {
    let id = UUID()
    let target: SharedLinkTarget
    let subject: String
}

/// Creates a public link through Immich, then shows and copies it.
struct ShareLinkSheet: View {
    let request: ShareRequest
    let client: ImmichClient
    let onDone: () -> Void

    private enum Expiry: String, CaseIterable, Identifiable {
        case never = "Never", hour = "In 1 hour", day = "In 1 day", week = "In 7 days", month = "In 30 days"
        var id: String { rawValue }
        var date: Date? {
            switch self {
            case .never: return nil
            case .hour: return Date().addingTimeInterval(3600)
            case .day: return Date().addingTimeInterval(86_400)
            case .week: return Date().addingTimeInterval(7 * 86_400)
            case .month: return Date().addingTimeInterval(30 * 86_400)
            }
        }
    }

    @State private var options = SharedLinkOptions()
    @State private var expiry: Expiry = .never
    @State private var creating = false
    @State private var link: URL?
    @State private var error: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share \(request.subject)").font(.headline)
            if let link {
                created(link)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                TextField("Description", text: $options.description, prompt: Text("Optional"))
                Picker("Expires", selection: $expiry) {
                    ForEach(Expiry.allCases) { Text($0.rawValue).tag($0) }
                }
                SecureField("Password", text: $options.password, prompt: Text("Optional"))
                Toggle("Allow downloads", isOn: $options.allowDownload)
                Toggle("Show metadata", isOn: $options.showMetadata)
                    .help("Lets visitors see dates, places and camera details")
            }
            Text("Anyone with the link can see these photos, without an Immich account.")
                .font(.caption).foregroundStyle(.secondary)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onDone() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Link") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating)
            }
        }
    }

    private func created(_ link: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(link.absoluteString)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                Button(copied ? "Copied" : "Copy") { copy(link) }
            }
            Text("Manage or revoke it under Shared Links.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Open in Browser") { NSWorkspace.shared.open(link) }
                Spacer()
                Button("Done") { onDone() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func create() {
        creating = true
        error = nil
        options.expiresAt = expiry.date
        Task {
            defer { creating = false }
            do {
                let created = try await client.createSharedLink(for: request.target, options: options)
                let url = created.url(webBase: await client.sharedLinkWebBase())
                copy(url)
                link = url
            } catch {
                self.error = "\(error.localizedDescription) Sharing needs the API key's sharedLink.create permission."
            }
        }
    }

    private func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        copied = true
    }
}

/// Every link the user has shared, with copy, open and revoke.
struct SharedLinksView: View {
    let loader: ThumbnailLoader

    @State private var links: [ImmichSharedLink]?
    @State private var webBase: URL?
    @State private var failure: String?
    @State private var actionError: String?
    @State private var revoking: ImmichSharedLink?

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView("Couldn't Load Shared Links", systemImage: "link",
                                       description: Text(failure))
            } else if let links, links.isEmpty {
                ContentUnavailableView("No Shared Links", systemImage: "link",
                                       description: Text("Share photos or an album from the viewer, a selection or Albums."))
            } else if let links {
                List(links) { link in row(link) }
            } else {
                ProgressView("Loading Shared Links…")
            }
        }
        .task { await load() }
        .confirmationDialog("Revoke this link?", isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
            Button("Revoke Link", role: .destructive) {
                if let link = revoking { revoke(link) }
                revoking = nil
            }
        } message: {
            Text("Anyone who has it can no longer open it. The photos themselves stay in Immich.")
        }
        .alert("Couldn't Revoke the Link", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private func row(_ link: ImmichSharedLink) -> some View {
        HStack(spacing: 12) {
            Group {
                if let id = link.coverAssetID {
                    AsyncTileImage { try await loader.image(for: id) }
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(link.title).font(.headline).lineLimit(1)
                Text(details(of: link)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let webBase {
                let url = link.url(webBase: webBase)
                Button("Copy Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                Button("Open") { NSWorkspace.shared.open(url) }
            }
            Button("Revoke…", role: .destructive) { revoking = link }
        }
        .padding(.vertical, 4)
    }

    private func details(of link: ImmichSharedLink) -> String {
        var parts = [link.album != nil ? "Album" : (link.assets.count == 1 ? "1 photo" : "\(link.assets.count) photos")]
        if let expiry = link.expiry {
            parts.append(link.isExpired()
                         ? "Expired"
                         : "Expires \(expiry.formatted(.relative(presentation: .named)))")
        }
        if link.hasPassword { parts.append("Password") }
        if !link.allowDownload { parts.append("No downloads") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let client = loader.client else {
            failure = "Connect to an Immich server in Settings first."
            return
        }
        do {
            async let base = client.sharedLinkWebBase()
            let loaded = try await client.sharedLinks()
            webBase = await base
            links = loaded.sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
        } catch {
            failure = "\(error.localizedDescription) Listing links needs the API key's sharedLink.read permission."
        }
    }

    private func revoke(_ link: ImmichSharedLink) {
        guard let client = loader.client else { return }
        Task {
            do {
                try await client.deleteSharedLink(id: link.id)
                links?.removeAll { $0.id == link.id }
            } catch {
                actionError = "\(error.localizedDescription) Revoking needs the API key's sharedLink.delete permission."
            }
        }
    }
}
