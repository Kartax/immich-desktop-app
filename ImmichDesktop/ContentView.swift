import SwiftUI
import ServiceManagement

struct ContentView: View {
    @Bindable var deletionBatch: DeletionBatch
    var watchedFolders: WatchedFolderBackup
    /// Closes the hosting window. Injected by the AppKit status-item controller that
    /// owns the settings window (there is no SwiftUI presentation to `dismiss`).
    var onClose: () -> Void = {}
    @State private var serverURL = AppConfig.serverURL ?? ""
    @State private var apiKey = AppConfig.apiKey ?? ""
    @State private var result: Result?
    @State private var busy = false
    @State private var showTimeline = AppConfig.showTimeline
    @State private var showAlbums   = AppConfig.showAlbums
    @State private var showPersons  = AppConfig.showPersons
    @State private var showPlaces   = AppConfig.showPlaces
    @State private var albumGroupingMode = AppConfig.albumGroupingMode
    @State private var personGroupingMode = AppConfig.personGroupingMode
    @State private var placeGroupingMode = AppConfig.placeGroupingMode
    @State private var restoringGroupingViews: Set<AdditionalView> = []
    @State private var groupingUpdateFailed = false
    @State private var configurationError: String?
    @State private var runOnStartup = SMAppService.mainApp.status == .enabled
    @State private var allowAIChanges = AppConfig.allowAIChanges
    @State private var spotlightIndexing = AppConfig.spotlightIndexing
    private let spotlight = SpotlightIndexer.shared
    @State private var copiedMCPSetup: String?

    private enum Result { case ok, failed }
    private enum AdditionalView: Hashable { case albums, persons, places }

    var body: some View {
        Form {
            Section {
                TextField("Server URL", text: $serverURL,
                          prompt: Text(verbatim: "http://192.168.1.10:2283"))
                    .textContentType(.URL)
                    .disabled(busy || deletionBatch.phase == .running)
                SecureField("API Key", text: $apiKey,
                            prompt: Text("Paste your Immich API key"))
                    .disabled(busy || deletionBatch.phase == .running)
            } header: {
                Text("Immich Server")
            }
            Section {
                HStack {
                    Button("Test Connection") { Task { await test() } }
                        .disabled(busy || deletionBatch.phase == .running)
                    Button("Save & Activate") { Task { await save() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || deletionBatch.phase == .running)
                    if busy { ProgressView().controlSize(.small) }
                    if let result {
                        Text(result == .ok ? "OK" : "Failed")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(result == .ok ? Color.green : Color.red)
                    }
                }
                Text("Stop or wait for gallery and Finder uploads before changing the connection or rebuilding Finder views.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let configurationError {
                    Text(configurationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Section {
                Toggle("All Photos", isOn: $showTimeline)
                    .onChange(of: showTimeline) { _, v in
                        AppConfig.showTimeline = v
                        Task { await DomainManager.signalRoot() }
                    }
                    .disabled(busy)
                Text("Always grouped by year and month")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 20)
            } header: {
                Text("Views in Finder")
            }
            Section {
                additionalViewRow(
                    "Albums", isOn: $showAlbums,
                    groupingMode: $albumGroupingMode, view: .albums)
                additionalViewRow(
                    "Persons", isOn: $showPersons,
                    groupingMode: $personGroupingMode, view: .persons)
                additionalViewRow(
                    "Places", isOn: $showPlaces,
                    groupingMode: $placeGroupingMode, view: .places)
                if groupingUpdateFailed {
                    Text("Finder could not be refreshed. Please try again.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Additional Views")
            }
            Section {
                Toggle("Allow deletions", isOn: $deletionBatch.allowDeletions)
                    .disabled(busy || deletionBatch.phase == .running)
                if deletionBatch.permission == .missing {
                    Text("Deletion is unavailable: this API key needs asset.delete permission.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Gallery deletions")
            }
            Section {
                ForEach(watchedFolders.folders) { folder in
                    let lost = watchedFolders.inaccessible.contains(folder.id)
                    HStack {
                        Toggle(isOn: Binding(
                            get: { folder.isEnabled },
                            set: { watchedFolders.setEnabled($0, for: folder.id) })) {
                            VStack(alignment: .leading) {
                                Text(folder.displayName)
                                Text(lost ? "Access lost. Remove and add this folder again." : folder.path)
                                    .font(.caption)
                                    .foregroundStyle(lost ? Color.red : Color.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Button { watchedFolders.remove(folder.id) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Stop watching this folder")
                    }
                }
                Button("Add Folder…") { chooseWatchedFolder() }
                Text("New photos and videos that appear directly in these folders are uploaded while the app runs. Subfolders and files already there are not included.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = watchedFolders.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Watched Folders")
            }
            Section {
                Toggle("Show photos in Spotlight", isOn: $spotlightIndexing)
                    .onChange(of: spotlightIndexing) { _, v in
                        AppConfig.spotlightIndexing = v
                        spotlight.apply()
                    }
                Text(spotlight.status.isEmpty
                     ? "Search people, places, dates and file names from Spotlight. Choosing a result opens it in the gallery."
                     : spotlight.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Spotlight")
            }
            Section {
                Toggle("Let AI tools change my library", isOn: $allowAIChanges)
                    .onChange(of: allowAIChanges) { _, v in AppConfig.allowAIChanges = v }
                Text("Claude and other AI tools can always search and view your library through this app. With this on they can also favorite, archive, edit albums, descriptions, dates and locations, and upload files. They can never delete.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let mcpPath = Self.mcpServerPath {
                    HStack {
                        Button("Copy Claude Code Command") {
                            copy("claude mcp add immich -- \"\(mcpPath)\"", as: "Claude Code command")
                        }
                        Button("Copy Claude Desktop Config") {
                            copy(Self.desktopConfig(path: mcpPath), as: "Claude Desktop config")
                        }
                    }
                    Text(copiedMCPSetup.map { "Copied the \($0)." }
                         ?? "For Claude Desktop, paste the config into Settings › Developer › Edit Config and restart Claude.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("AI Tools (MCP)")
            }
            Section {
                Toggle("Run on startup", isOn: $runOnStartup)
                    .onChange(of: runOnStartup) { _, v in setRunOnStartup(v) }
            } header: {
                Text("System")
            }
        }
        .formStyle(.grouped)
        .disabled(deletionBatch.phase == .running)
        .padding()
        .task { await deletionBatch.refreshCapabilities() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            runOnStartup = SMAppService.mainApp.status == .enabled
        }
    }

    /// The bundled MCP server that AI tools launch; it reads this app's settings.
    static var mcpServerPath: String? {
        Bundle.main.url(forAuxiliaryExecutable: "immich-mcp")?.path
    }

    static func desktopConfig(path: String) -> String {
        let config: [String: Any] = ["mcpServers": ["immich": ["command": path, "args": [String]()]]]
        let data = (try? JSONSerialization.data(
            withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func copy(_ text: String, as label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedMCPSetup = label
    }

    private func additionalViewRow(
        _ title: String,
        isOn: Binding<Bool>,
        groupingMode: Binding<AppConfig.FolderGroupingMode>,
        view: AdditionalView
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(title, isOn: isOn)
                .onChange(of: isOn.wrappedValue) { _, enabled in
                    setVisibility(enabled, for: view)
                }
                .disabled(busy)
            Picker("Group by year and month", selection: groupingMode) {
                ForEach(AppConfig.FolderGroupingMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .padding(.leading, 20)
            .disabled(!isOn.wrappedValue || busy)
            .onChange(of: groupingMode.wrappedValue) { _, mode in
                Task { await applyGroupingMode(mode, for: view) }
            }
        }
    }

    private func setVisibility(_ enabled: Bool, for view: AdditionalView) {
        switch view {
        case .albums: AppConfig.showAlbums = enabled
        case .persons: AppConfig.showPersons = enabled
        case .places: AppConfig.showPlaces = enabled
        }
        Task { await DomainManager.signalRoot() }
    }

    @MainActor
    private func applyGroupingMode(
        _ mode: AppConfig.FolderGroupingMode,
        for view: AdditionalView
    ) async {
        if restoringGroupingViews.remove(view) != nil {
            return
        }

        guard !busy, deletionBatch.phase != .running else {
            restoreDisplayedGroupingMode(configuredGroupingMode(for: view), for: view)
            return
        }

        let previousMode = configuredGroupingMode(for: view)
        guard previousMode != mode else { return }

        busy = true
        result = nil
        configurationError = nil
        groupingUpdateFailed = false

        do {
            guard !UploadActivity.hasActiveTransfers else {
                configurationError = "Stop or wait for gallery and Finder uploads before changing Finder grouping."
                restoreDisplayedGroupingMode(previousMode, for: view)
                busy = false
                return
            }
            let lease = try UploadActivity.beginConfigurationChange()
            defer { lease.finish() }
            try await DomainManager.ensureNoPendingUploads()
            setGroupingMode(mode, for: view)
            guard AppConfig.isConfigured else {
                busy = false
                return
            }
            do {
                try await DomainManager.activate(reset: true, configurationLease: lease)
                AppConfig.completeGroupingModeMigration()
            } catch {
                setGroupingMode(previousMode, for: view)
                throw error
            }
        } catch {
            fpLog.error(
                "Grouping setting update failed: \(error.localizedDescription, privacy: .public)"
            )
            configurationError = error.localizedDescription
            restoreDisplayedGroupingMode(previousMode, for: view)
            groupingUpdateFailed = true
        }
        busy = false
    }

    private func setGroupingMode(
        _ mode: AppConfig.FolderGroupingMode,
        for view: AdditionalView
    ) {
        switch view {
        case .albums: AppConfig.albumGroupingMode = mode
        case .persons: AppConfig.personGroupingMode = mode
        case .places: AppConfig.placeGroupingMode = mode
        }
    }

    private func configuredGroupingMode(
        for view: AdditionalView
    ) -> AppConfig.FolderGroupingMode {
        switch view {
        case .albums: AppConfig.albumGroupingMode
        case .persons: AppConfig.personGroupingMode
        case .places: AppConfig.placeGroupingMode
        }
    }

    private func restoreDisplayedGroupingMode(
        _ mode: AppConfig.FolderGroupingMode,
        for view: AdditionalView
    ) {
        switch view {
        case .albums where albumGroupingMode != mode:
            restoringGroupingViews.insert(view)
            albumGroupingMode = mode
        case .persons where personGroupingMode != mode:
            restoringGroupingViews.insert(view)
            personGroupingMode = mode
        case .places where placeGroupingMode != mode:
            restoringGroupingViews.insert(view)
            placeGroupingMode = mode
        default:
            break
        }
    }

    @MainActor
    private func chooseWatchedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach { watchedFolders.add($0) }
    }

    @MainActor
    private func setRunOnStartup(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            runOnStartup = SMAppService.mainApp.status == .enabled
        } catch {
            runOnStartup = SMAppService.mainApp.status == .enabled
        }
    }

    @MainActor
    private func test() async {
        guard deletionBatch.phase != .running else { return }
        busy = true; result = nil; defer { busy = false }
        guard let client = ImmichClient(serverURL: serverURL, apiKey: apiKey) else {
            result = .failed; return
        }
        do {
            _ = try await client.albums()
            result = .ok
            await deletionBatch.refreshCapabilities()
        } catch {
            result = .failed
        }
    }

    @MainActor
    private func save() async {
        guard deletionBatch.phase != .running else { return }
        busy = true; result = nil; configurationError = nil
        defer { busy = false }
        guard !UploadActivity.hasActiveTransfers else {
            configurationError = "Stop or wait for gallery and Finder uploads before changing the connection."
            return
        }
        do {
            let lease = try UploadActivity.beginConfigurationChange()
            defer { lease.finish() }
            try await DomainManager.ensureNoPendingUploads()
            AppConfig.set(serverURL: serverURL, apiKey: apiKey)
            await deletionBatch.refreshCapabilities()
            try await DomainManager.activate(reset: true, configurationLease: lease)
            AppConfig.completeGroupingModeMigration()
            await ConnectionMonitor.shared.check()   // refresh the menu bar icon right away
            result = .ok
            try? await Task.sleep(for: .seconds(0.8))   // show success briefly, then close
            onClose()
        } catch {
            result = .failed
            configurationError = error.localizedDescription
        }
    }
}

private extension AppConfig.FolderGroupingMode {
    var title: String {
        switch self {
        case .never: "Never"
        case .atLeast500: "500 files or more"
        case .always: "Always"
        }
    }
}
