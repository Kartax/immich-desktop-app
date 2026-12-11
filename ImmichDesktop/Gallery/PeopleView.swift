import SwiftUI

/// Name, merge and hide the people Immich's face recognition found. Search by person
/// is only as good as these names, so naming is inline: type under a face and press Return.
struct PeopleView: View {
    let loader: ThumbnailLoader
    let onOpen: (GalleryCollection) -> Void

    enum Filter: String, CaseIterable, Identifiable {
        case named = "Named", unnamed = "Unnamed", hidden = "Hidden"
        var id: Self { self }
    }

    @State private var people: [ImmichPerson] = []
    @State private var nextPage: Int? = 1
    @State private var total: Int?
    @State private var loading = false
    @State private var failure: String?
    @State private var filter: Filter = .named
    @State private var search = ""
    @State private var counts: [String: Int] = [:]
    @State private var drafts: [String: String] = [:]
    @State private var renaming: ImmichPerson?
    @State private var mergeSource: ImmichPerson?
    @State private var pendingMerge: (source: ImmichPerson, target: ImmichPerson)?
    @State private var faceVersion = 0

    private var named: [ImmichPerson] { people.filter { !($0.name ?? "").isEmpty } }

    private var shown: [ImmichPerson] {
        let base: [ImmichPerson] = switch filter {
        case .named: people.filter { !($0.name ?? "").isEmpty && $0.isHidden != true }
        case .unnamed: people.filter { ($0.name ?? "").isEmpty && $0.isHidden != true }
        case .hidden: people.filter { $0.isHidden == true }
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return base }
        return base.filter { ($0.name ?? "").localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if filter != .unnamed {
                    TextField("Filter by name", text: $search)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                }
                Spacer()
                if let failure { Text(failure).font(.callout).foregroundStyle(.red).lineLimit(1) }
                if let total { Text("\(total.formatted()) people").font(.callout).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)

            if people.isEmpty && loading {
                ProgressView("Loading People…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty && nextPage == nil {
                ContentUnavailableView(emptyTitle, systemImage: "person.2",
                                       description: Text(emptyDescription))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    if filter == .unnamed {
                        Text("Type a name under a face and press Return. A name that already exists merges the two.")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding([.horizontal, .top], 20)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 16)], spacing: 20) {
                        ForEach(shown, id: \.id) { person in
                            tile(person)
                        }
                        if nextPage != nil {
                            // Restarts after each page: a filter can leave the spinner
                            // on screen, where onAppear would not fire again.
                            ProgressView().task(id: people.count) { await loadMore() }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .task { if people.isEmpty { await loadMore() } }
        .sheet(item: $renaming) { person in
            RenameSheet(name: person.name ?? "") { name in
                renaming = nil
                if let name { commitName(name, for: person) }
            }
        }
        .sheet(item: $mergeSource) { source in
            MergePicker(source: source, candidates: named.filter { $0.id != source.id }, loader: loader) { target in
                mergeSource = nil
                if let target { pendingMerge = (source, target) }
            }
        }
        .confirmationDialog(mergeTitle, isPresented: Binding(
            get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } })) {
            Button("Merge") {
                if let merge = pendingMerge { self.merge(merge.source, into: merge.target) }
            }
        } message: {
            Text("All faces of both become one person. This can't be undone.")
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .named: "No Named People"
        case .unnamed: "Everyone Has a Name"
        case .hidden: "No Hidden People"
        }
    }

    private var emptyDescription: String {
        switch filter {
        case .named: "Name people under Unnamed to search for them."
        case .unnamed: "Every face group Immich found is named."
        case .hidden: "People you hide appear here, so you can show them again."
        }
    }

    private var mergeTitle: String {
        guard let merge = pendingMerge else { return "" }
        return "Merge \(merge.source.name.flatMap { $0.isEmpty ? nil : $0 } ?? "this person") into \(merge.target.name ?? "")?"
    }

    // MARK: Tile

    private func tile(_ person: ImmichPerson) -> some View {
        let name = person.name ?? ""
        return VStack(spacing: 6) {
            Button {
                onOpen(GalleryCollection(source: .person(id: person.id), title: name.isEmpty ? "Unnamed" : name))
            } label: {
                AsyncTileImage { try await face(for: person) }
                    .id("\(person.id)-\(faceVersion)")
                    .frame(width: 112, height: 112)
                    .clipShape(Circle())
                    .opacity(person.isHidden == true ? 0.5 : 1)
            }
            .buttonStyle(.plain)
            if name.isEmpty {
                TextField("Add a name", text: Binding(
                    get: { drafts[person.id] ?? "" }, set: { drafts[person.id] = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.center)
                    .frame(width: 120)
                    .onSubmit { commitName(drafts[person.id] ?? "", for: person) }
            } else {
                Text(name).font(.callout).lineLimit(1).frame(width: 124)
            }
            Text(counts[person.id].map { "\($0.formatted()) \($0 == 1 ? "item" : "items")" } ?? " ")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { await loadCount(person) }
        .contextMenu {
            Button(name.isEmpty ? "Name…" : "Rename…") { renaming = person }
            Button("Merge Into…") { mergeSource = person }
                .disabled(named.filter { $0.id != person.id }.isEmpty)
            Button(person.isHidden == true ? "Show" : "Hide") { setHidden(person.isHidden != true, for: person) }
        }
    }

    /// The face crop, or for people the server has no crop for yet, their first photo.
    private func face(for person: ImmichPerson) async throws -> NSImage {
        do {
            return try await loader.personImage(for: person.id)
        } catch {
            guard let client = loader.client,
                  let first = try await client.assets(forPerson: person.id, page: 1, size: 1).assets.first
            else { throw error }
            return try await loader.image(for: first.id)
        }
    }

    // MARK: Loading

    private func loadMore() async {
        guard let page = nextPage, !loading else { return }
        guard let client = loader.client else {
            failure = "Configure your Immich server in Settings first."
            nextPage = nil
            return
        }
        loading = true
        defer { loading = false }
        do {
            let result = try await client.peoplePage(page: page)
            let known = Set(people.map(\.id))
            people += result.people.filter { !known.contains($0.id) }
            total = result.total ?? total
            nextPage = result.hasNextPage && !result.people.isEmpty ? page + 1 : nil
        } catch {
            failure = error.localizedDescription
            nextPage = nil
        }
    }

    private func loadCount(_ person: ImmichPerson) async {
        guard counts[person.id] == nil, let client = loader.client,
              let count = try? await client.personAssetCount(id: person.id) else { return }
        counts[person.id] = count
    }

    // MARK: Changes

    private func replace(_ id: String, with person: ImmichPerson?) {
        guard let index = people.firstIndex(where: { $0.id == id }) else { return }
        if let person { people[index] = person } else { people.remove(at: index) }
    }

    private func commitName(_ raw: String, for person: ImmichPerson) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != person.name, let client = loader.client else { return }
        if let existing = named.first(where: { $0.id != person.id && ($0.name ?? "").caseInsensitiveCompare(name) == .orderedSame }) {
            pendingMerge = (person, existing)
            return
        }
        Task {
            do {
                try await client.updatePerson(id: person.id, name: name)
                drafts[person.id] = nil
                replace(person.id, with: ImmichPerson(id: person.id, name: name,
                                                      numberOfAssets: person.numberOfAssets, isHidden: person.isHidden))
                failure = nil
            } catch {
                failure = "Couldn't rename: \(error.localizedDescription)"
            }
        }
    }

    private func setHidden(_ hidden: Bool, for person: ImmichPerson) {
        guard let client = loader.client else { return }
        Task {
            do {
                try await client.updatePerson(id: person.id, isHidden: hidden)
                replace(person.id, with: ImmichPerson(id: person.id, name: person.name,
                                                      numberOfAssets: person.numberOfAssets, isHidden: hidden))
                failure = nil
            } catch {
                failure = "Couldn't update: \(error.localizedDescription)"
            }
        }
    }

    private func merge(_ source: ImmichPerson, into target: ImmichPerson) {
        pendingMerge = nil
        guard let client = loader.client else { return }
        Task {
            do {
                try await client.mergePeople(into: target.id, others: [source.id])
                drafts[source.id] = nil
                replace(source.id, with: nil)
                counts[target.id] = nil
                if let added = counts.removeValue(forKey: source.id), let count = try? await client.personAssetCount(id: target.id) {
                    counts[target.id] = max(count, added)
                }
                faceVersion += 1
                failure = nil
            } catch {
                failure = "Couldn't merge: \(error.localizedDescription)"
            }
        }
    }
}

extension ImmichPerson: Identifiable {}

private struct RenameSheet: View {
    @State var name: String
    let done: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Name").font(.headline)
            TextField("Name", text: $name).frame(width: 260).onSubmit { done(name) }
            HStack {
                Spacer()
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Save") { done(name) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }
}

private struct MergePicker: View {
    let source: ImmichPerson
    let candidates: [ImmichPerson]
    let loader: ThumbnailLoader
    let done: (ImmichPerson?) -> Void
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Merge \((source.name ?? "").isEmpty ? "this person" : source.name!) into…").font(.headline)
            TextField("Search names", text: $search).textFieldStyle(.roundedBorder)
            List(candidates.filter { search.isEmpty || ($0.name ?? "").localizedCaseInsensitiveContains(search) }, id: \.id) { person in
                Button {
                    done(person)
                } label: {
                    HStack {
                        AsyncTileImage { try await loader.personImage(for: person.id) }
                            .frame(width: 32, height: 32).clipShape(Circle())
                        Text(person.name ?? "")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(width: 320, height: 360)
            HStack { Spacer(); Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction) }
        }
        .padding()
    }
}
