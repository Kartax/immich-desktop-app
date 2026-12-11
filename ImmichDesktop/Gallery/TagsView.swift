import SwiftUI

/// Immich tags arranged by their `value` paths: "Trips/Utah" sits under "Trips".
struct TagNode: Identifiable, Hashable {
    let tag: ImmichTag
    var children: [TagNode]?
    var id: String { tag.id }

    /// A tag whose parent is not in the list (deleted, or not readable) stays at the top.
    static func tree(_ tags: [ImmichTag]) -> [TagNode] {
        let byValue = Dictionary(tags.map { ($0.value, $0) }, uniquingKeysWith: { first, _ in first })
        var childrenOf: [String: [ImmichTag]] = [:]
        var roots: [ImmichTag] = []
        for tag in byValue.values {
            if let parent = parentValue(of: tag.value), byValue[parent] != nil {
                childrenOf[parent, default: []].append(tag)
            } else {
                roots.append(tag)
            }
        }
        func build(_ tags: [ImmichTag]) -> [TagNode] {
            tags.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { tag in
                    let kids = childrenOf[tag.value].map(build)
                    return TagNode(tag: tag, children: kids?.isEmpty == false ? kids : nil)
                }
        }
        return build(roots)
    }

    static func parentValue(of value: String) -> String? {
        guard let slash = value.lastIndex(of: "/") else { return nil }
        let parent = String(value[..<slash])
        return parent.isEmpty ? nil : parent
    }

    /// Trims each path part and drops empty ones, so " Trips / Utah/" becomes "Trips/Utah".
    static func normalizedPath(_ text: String) -> String {
        text.split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }
}

/// The Tags section: every tag as an outline; opening one lists its Assets.
struct TagsView: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void

    @State private var tags: [ImmichTag]?
    @State private var failure: String?
    @State private var actionError: String?
    @State private var creating = false
    @State private var deleting: ImmichTag?
    @State private var nameField = ""

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Load Tags", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let tags, tags.isEmpty {
                ContentUnavailableView {
                    Label("No Tags", systemImage: "tag")
                } description: {
                    Text("Tag photos from the selection bar, or create a tag here.")
                } actions: {
                    Button("New Tag…") { startCreating() }
                }
            } else if let tags {
                List {
                    OutlineGroup(TagNode.tree(tags), children: \.children) { node in
                        Button {
                            onOpen(GalleryCollection(source: .tag(id: node.tag.id), title: node.tag.value))
                        } label: {
                            Label(node.tag.name, systemImage: "tag")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("New Tag Inside…") { startCreating(under: node.tag) }
                            Button("Delete Tag…", role: .destructive) { deleting = node.tag }
                        }
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack {
                        Text("\(tags.count) \(tags.count == 1 ? "tag" : "tags")")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("New Tag…", systemImage: "plus") { startCreating() }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            } else {
                ProgressView("Loading Tags…")
            }
        }
        .task { await load() }
        .alert("New Tag", isPresented: $creating) {
            TextField("Name, or Parent/Child", text: $nameField)
            Button("Create") {
                let path = TagNode.normalizedPath(nameField)
                run { _ = try await $0.upsertTag(path: path) }
            }
            .disabled(TagNode.normalizedPath(nameField).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \u{201C}\(deleting?.value ?? "")\u{201D}?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete Tag", role: .destructive) {
                if let tag = deleting { run { try await $0.deleteTag(id: tag.id) } }
            }
        } message: {
            Text("The tag and the tags inside it are deleted. The photos and videos stay in your library.")
        }
        .alert("Couldn't Change the Tag", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private func startCreating(under parent: ImmichTag? = nil) {
        nameField = parent.map { $0.value + "/" } ?? ""
        creating = true
    }

    private func load() async {
        guard let client = loader.client else { return }
        do {
            tags = try await client.tags()
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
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
}
