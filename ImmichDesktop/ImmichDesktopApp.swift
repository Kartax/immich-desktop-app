import SwiftUI
import AppKit
import CoreSpotlight
import Observation

@main
struct ImmichDesktopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The UI lives entirely in the AppKit status item (see AppDelegate); this app
        // has no normal window. A `Settings` scene satisfies the `App` protocol without
        // showing anything (the app is LSUIElement, so it's never surfaced).
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var galleryWindow: NSWindow?
    private var importWindow: NSWindow?
    private var photosMigrationWindow: NSWindow?
    private var bulkImportWindow: NSWindow?
    private let downloadBatch = DownloadBatch()
    private let copyBatch = CopyBatch()
    private let deletionBatch = DeletionBatch()
    private let uploadBatch = UploadBatch()
    private lazy var watchedFolders = WatchedFolderBackup(uploadBatch: uploadBatch)
    private lazy var deviceImport = DeviceImportModel(uploadBatch: uploadBatch)
    private lazy var photosMigration = PhotosMigration(uploadBatch: uploadBatch)
    private lazy var bulkImporter = BulkImporter(uploadBatch: uploadBatch)
    private var uploadStatusMenuItem: NSMenuItem?
    private var domainActivationTask: Task<Void, Never>?
    private var terminationInProgress = false

    // Menu bar icon — same SF Symbol as the Finder sidebar (FileProviderExt Info.plist
    // CFBundleSymbolName), so menu bar and Finder match. A template image so the system
    // tints it for light/dark menu bars; dimming when disconnected is done with the
    // button's `appearsDisabled`, the standard "inactive status item" mechanism.
    private static let icon: NSImage? = {
        let image = NSImage(systemSymbolName: "camera.aperture",
                            accessibilityDescription: "Immich Desktop")
        image?.isTemplate = true
        return image
    }()
    /// A Spotlight result for an Immich photo was chosen: show it in the gallery.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return false }
        showAsset(id: id)
        return true
    }

    /// A tapped widget photo opens it in the gallery.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let id = urls.lazy.compactMap(WidgetPhotos.assetID(from:)).first else { return }
        showAsset(id: id)
    }

    /// Opens the gallery on one Asset; used by Spotlight results, Shortcuts and the widget.
    func showAsset(id: String) {
        GalleryOpenRequest.pendingAssetID = id
        showGallery()
        NotificationCenter.default.post(name: GalleryOpenRequest.notification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read before anything else handles an Apple event: once another event is
        // processed, currentAppleEvent no longer describes how the app was launched.
        let launchedAtLogin = Self.launchedAsLoginItem
        setupStatusItem()
        NSApp.mainMenu = Self.makeMainMenu()

        // Re-mount Immich in Finder automatically if it has been configured before,
        // so launching the app brings the integration back without re-activating.
        if AppConfig.isConfigured {
            domainActivationTask = Task {
                do {
                    // A previous app instance may have left Finder working. Do
                    // not migrate layout preferences beneath those transfers.
                    if let lease = try? UploadActivity.beginConfigurationChange() {
                        defer { lease.finish() }
                        try await DomainManager.ensureNoPendingUploads()
                        let migrated = AppConfig.migrateGroupingModesIfNeeded()
                        try await DomainManager.activate(reset: migrated, configurationLease: lease)
                        if migrated { AppConfig.completeGroupingModeMigration() }
                    } else {
                        try await DomainManager.activate(reset: false)
                    }
                    // Fetches photos added to kept albums since the extension last ran.
                    if !AppConfig.offlineAlbums.pinned.isEmpty {
                        await DomainManager.signalOfflineAlbumChanges()
                    }
                } catch {
                    fpLog.error(
                        "Domain activation failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            Task {
                await domainActivationTask?.value
                await deletionBatch.refreshCapabilities()
                await DomainManager.signalDeletionChanges()
            }
            // Opened by the user (Dock, Finder, Spotlight): show the gallery. Started
            // at login: stay quietly in the menu bar.
            if !launchedAtLogin { showGallery() }
        } else {
            // Nothing set up yet — bring the settings window up so the app is usable.
            showSettings()
        }

        // Begin polling server reachability and checking for newer releases, then
        // reflect both states on the status item.
        ConnectionMonitor.shared.start()
        UpdateChecker.shared.start()
        SpotlightIndexer.shared.apply()
        trackStatusState()
        trackDeletionState()
        trackUploadState()
        trackUploadCompletions()
        if AppConfig.isConfigured { watchedFolders.start() }
    }

    /// Keep the app alive when the settings window is closed (it's a menu bar app).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening the app again while it runs (Dock, Finder, Spotlight) brings up a window
    /// when none is showing; otherwise AppKit just brings the open ones forward.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        if AppConfig.isConfigured { showGallery() } else { showSettings() }
        return false
    }

    private static var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    // MARK: - Status item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.icon
        item.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self          // rebuilt on open (menuNeedsUpdate)
        item.menu = menu
        statusItem = item
        updateIconState()
    }

    /// Dim the icon when disconnected and append a small update marker when needed.
    @MainActor private func updateIconState() {
        guard let button = statusItem?.button else { return }
        button.appearsDisabled = !ConnectionMonitor.shared.status.isConnected

        if case .updateAvailable(let latest) = UpdateChecker.shared.state {
            button.title = "!"
            button.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize,
                                            weight: .bold)
            button.toolTip = "Immich Desktop v\(latest) is available"
        } else {
            button.title = ""
            button.toolTip = nil
        }
    }

    /// Observe connection and update state, then re-apply the status item on each change.
    /// Re-arms itself because `withObservationTracking` fires `onChange` only once.
    @MainActor private func trackStatusState() {
        withObservationTracking {
            updateIconState()
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackStatusState() }
        }
    }

    /// Signals are app-owned too: closing the gallery must not lose Finder updates.
    private func trackDeletionState() {
        withObservationTracking {
            _ = deletionBatch.successfulAssetIDs
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.trackDeletionState()
                await DomainManager.signalDeletionChanges()
            }
        }
    }

    private func trackUploadState() {
        withObservationTracking {
            _ = uploadBatch.isRunning
            _ = uploadBatch.currentFilename
            _ = uploadBatch.fractionCompleted
            _ = uploadBatch.retrying
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.trackUploadState()
                self.statusItem.button?.toolTip = self.uploadBatch.isRunning
                    ? self.uploadBatch.summary : nil
                self.uploadStatusMenuItem?.title = self.uploadBatch.summary
            }
        }
    }

    private func trackUploadCompletions() {
        withObservationTracking {
            _ = uploadBatch.revision
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.trackUploadCompletions()
                await DomainManager.signalUploadChanges()
            }
        }
    }

    // MARK: - Menu (rebuilt each time it opens, so the update state is current)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        uploadStatusMenuItem = nil

        let version = menu.addItem(withTitle: "Immich Desktop \(Self.versionString)",
                                   action: nil, keyEquivalent: "")
        version.isEnabled = false

        addUpdateItems(to: menu)
        addUploadItems(to: menu)

        menu.addItem(.separator())
        // Always enabled — the gallery itself renders a "not configured" state.
        let gallery = menu.addItem(withTitle: "View Gallery", action: #selector(openGallery),
                                   keyEquivalent: "")
        gallery.target = self
        gallery.image = Self.icon    // same symbol as tray + Finder sidebar
        let finder = menu.addItem(withTitle: "Open Finder", action: #selector(openFinder),
                                  keyEquivalent: "")
        finder.target = self
        finder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Open Finder")
        finder.isEnabled = AppConfig.isConfigured
        menu.addItem(withTitle: "Import from Device…", action: #selector(AppDelegate.openImport), keyEquivalent: "")
            .target = self
        let migrate = menu.addItem(withTitle: "Move Photos Library…", action: #selector(AppDelegate.openPhotosMigration), keyEquivalent: "")
        migrate.target = self
        migrate.isEnabled = AppConfig.isConfigured
        let bulk = menu.addItem(withTitle: "Bulk Import…", action: #selector(openBulkImport), keyEquivalent: "")
        bulk.target = self
        bulk.image = NSImage(systemSymbolName: "square.and.arrow.up.on.square", accessibilityDescription: "Bulk Import")
        menu.addItem(withTitle: "Open Settings…", action: #selector(AppDelegate.openSettings), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Immich Desktop", action: #selector(quit), keyEquivalent: "")
            .target = self
    }

    /// State-dependent update row. Report-only and runs in the background, so transient
    /// states (idle/checking/failed) show nothing — nobody happens to have the menu open
    /// for those. Only the settled, meaningful outcomes get a row.
    private func addUpdateItems(to menu: NSMenu) {
        switch UpdateChecker.shared.state {
        case .upToDate:
            menu.addItem(withTitle: "You're up to date", action: nil, keyEquivalent: "")
                .isEnabled = false
        case .updateAvailable(let latest):
            menu.addItem(withTitle: "New version available (v\(latest))",
                         action: #selector(openDownloadPage), keyEquivalent: "").target = self
        case .idle, .checking, .failed:
            break
        }
    }

    private func addUploadItems(to menu: NSMenu) {
        guard uploadBatch.isRunning || uploadBatch.hasResult else { return }
        menu.addItem(.separator())
        uploadStatusMenuItem = menu.addItem(withTitle: uploadBatch.summary, action: nil, keyEquivalent: "")
        uploadStatusMenuItem?.isEnabled = false
        if uploadBatch.isRunning {
            menu.addItem(withTitle: "Stop Uploads", action: #selector(stopUploads), keyEquivalent: "").target = self
        } else {
            if uploadBatch.canRetry {
                menu.addItem(withTitle: "Retry Failed Files", action: #selector(retryUploads), keyEquivalent: "").target = self
            }
            menu.addItem(withTitle: "Dismiss Upload Result", action: #selector(dismissUploads), keyEquivalent: "").target = self
        }
        if !uploadBatch.failures.isEmpty {
            let item = menu.addItem(withTitle: "Upload Failures (\(uploadBatch.failures.count))", action: nil, keyEquivalent: "")
            let failures = NSMenu()
            for failure in uploadBatch.failures {
                failures.addItem(withTitle: "\(failure.filename): \(failure.message)", action: nil, keyEquivalent: "").isEnabled = false
            }
            item.submenu = failures
        }
    }

    @objc private func stopUploads() { uploadBatch.cancel() }
    @objc private func retryUploads() {
        guard !terminationInProgress, deletionBatch.phase != .running,
              downloadBatch.phase != .running, !copyBatch.isRunning else { return }
        uploadBatch.retryFailures()
    }
    @objc private func dismissUploads() { uploadBatch.dismissResult() }

    // MARK: - Menu actions

    @objc private func openSettings() {
        let activationTask = domainActivationTask
        Task {
            await activationTask?.value
            showSettings()
        }
    }

    @objc private func openGallery() { showGallery() }
    @objc private func openImport() { showImport() }
    @objc private func openPhotosMigration() { showPhotosMigration() }
    @objc private func openBulkImport() { showBulkImport() }

    @objc private func openFinder() {
        let activationTask = domainActivationTask
        Task {
            await activationTask?.value
            do {
                let rootURL = try await DomainManager.userVisibleRootURL()
                NSWorkspace.shared.activateFileViewerSelecting([rootURL])
            } catch {
                fpLog.error(
                    "Opening Finder failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    @objc private func openDownloadPage() { NSWorkspace.shared.open(UpdateChecker.downloadPageURL) }
    @objc private func quit() { NSApplication.shared.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationInProgress else { return .terminateLater }
        if photosMigration.isBusy {
            let alert = NSAlert()
            alert.messageText = "Photos library move in progress"
            alert.informativeText = "Quitting pauses the move. Items already uploaded stay in Immich, and the move continues where it stopped the next time you open Move Photos Library."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Keep Moving")
            alert.addButton(withTitle: "Pause and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            photosMigration.pause()
        }
        if uploadBatch.isRunning {
            let alert = NSAlert()
            alert.messageText = "Uploads in progress"
            alert.informativeText = "Completed assets remain in your library. Unfinished gallery uploads will stop and will not resume after relaunch. A request already sent may still complete on the server. Finder transfers continue independently."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Keep Uploading")
            alert.addButton(withTitle: "Quit and Stop Uploads").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            uploadBatch.cancel()
        }
        if bulkImporter.isActive {
            let alert = NSAlert()
            alert.messageText = "Bulk import in progress"
            alert.informativeText = "Quitting pauses the import after the current files. Progress is saved, and you can resume it from Bulk Import the next time you open the app."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Keep Importing")
            alert.addButton(withTitle: "Pause and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        if deletionBatch.phase == .running {
            let alert = NSAlert()
            alert.messageText = "Deletion in progress"
            alert.informativeText = "Quitting stops unsent deletions and waits for the current request to finish. Its outcome will be retained when you next open the gallery."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Continue Deletion")
            alert.addButton(withTitle: "Stop and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            deletionBatch.stop()
        }
        if downloadBatch.phase == .running {
            let alert = NSAlert()
            alert.messageText = "Download in progress"
            alert.informativeText = "Quitting now will cancel the active Download batch."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Continue Download")
            let cancelButton = alert.addButton(withTitle: "Quit and Cancel Download")
            cancelButton.hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            downloadBatch.cancel()
        }

        terminationInProgress = true
        watchedFolders.stop()
        deviceImport.prepareForTermination()
        Task { @MainActor in
            await photosMigration.waitForCompletion()
            await bulkImporter.pauseAndWait()
            await uploadBatch.waitForCompletion()
            await deletionBatch.waitForCompletion()
            while downloadBatch.phase == .running {
                await Task.yield()
            }
            await DomainManager.signalDeletionChanges()
            await DomainManager.signalUploadChanges()
            // Keep the domain mounted: macOS owns unfinished Finder work and
            // may start its next transfer after this process has exited.
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Settings window (AppKit-hosted SwiftUI)

    @MainActor private func showSettings() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if settingsWindow == nil {
            let content = ContentView(deletionBatch: deletionBatch, watchedFolders: watchedFolders,
                                      onClose: { [weak self] in self?.settingsWindow?.close() })
                .frame(width: 500, height: 780)
            let window = NSWindow(contentViewController: NSHostingController(rootView: content))
            window.title = "Immich Desktop"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            window.delegate = self
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Import window (AppKit-hosted SwiftUI)

    @MainActor private func showImport() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if importWindow == nil {
            let view = DeviceImportView(model: deviceImport,
                                        canStartOperation: { [weak self] in
                                            self?.terminationInProgress == false
                                        })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Import from Device"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 900, height: 620))
            window.contentMinSize = NSSize(width: 720, height: 460)
            // As with the gallery: keep the NSWindow, drop its SwiftUI hierarchy on close.
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("ImportWindow")
            window.delegate = self
            importWindow = window
            deviceImport.windowOpened()
        }
        importWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Gallery window (AppKit-hosted SwiftUI)

    @MainActor private func showGallery() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if galleryWindow == nil {
            let window = NSWindow(contentViewController:
                NSHostingController(rootView: GalleryView(downloadBatch: downloadBatch,
                                                         copyBatch: copyBatch,
                                                         deletionBatch: deletionBatch,
                                                         uploadBatch: uploadBatch,
                                                         canStartOperation: { [weak self] in
                                                             self?.terminationInProgress == false
                                                         })))
            window.title = "Immich Desktop"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            // An LSUIElement app's windows don't get full-screen support by default.
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.setContentSize(NSSize(width: 1000, height: 700))
            window.contentMinSize = NSSize(width: 640, height: 480)
            // The gallery owns its timeline and selection only for this window.
            // windowWillClose drops the SwiftUI hierarchy and its thumbnail cache
            // before the next open, while retaining the NSWindow itself so closing
            // the last visible window cannot terminate this menu-bar app.
            window.isReleasedWhenClosed = false
            window.center()
            // Reopen where the user last left it; the centered default applies once.
            window.setFrameAutosaveName("GalleryWindow")
            window.delegate = self
            galleryWindow = window
        }
        galleryWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Photos library migration window (AppKit-hosted SwiftUI)

    @MainActor private func showPhotosMigration() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if photosMigrationWindow == nil {
            let window = NSWindow(contentViewController:
                NSHostingController(rootView: PhotosMigrationView(migration: photosMigration)))
            window.title = "Move Photos Library"
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 520, height: 480))
            window.isReleasedWhenClosed = false
            window.center()
            window.delegate = self
            photosMigrationWindow = window
        }
        photosMigrationWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Bulk import window (AppKit-hosted SwiftUI)

    @MainActor private func showBulkImport() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if bulkImportWindow == nil {
            let window = NSWindow(contentViewController:
                NSHostingController(rootView: BulkImportView(importer: bulkImporter)))
            window.title = "Bulk Import"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            window.contentMinSize = NSSize(width: 560, height: 520)
            // The importer is app-owned and keeps running while this window is closed.
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("BulkImportWindow")
            window.delegate = self
            bulkImportWindow = window
        }
        bulkImportWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === importWindow {
            window.contentViewController = nil
            importWindow = nil
            deviceImport.windowClosed()
        }
        if window === galleryWindow {
            // Drop the SwiftUI hierarchy before releasing the window. The
            // app-owned operation batches remain alive independently of the gallery.
            window.contentViewController = nil
            galleryWindow = nil
        }
        if window === photosMigrationWindow {
            // The migration itself is app-owned and keeps running without its window.
            window.contentViewController = nil
            photosMigrationWindow = nil
        }
        if window === bulkImportWindow {
            window.contentViewController = nil
            bulkImportWindow = nil
        }
        // While a window is open the app shows a Dock icon and main menu, so it can
        // be switched to like any other app; with none left it is menu-bar only again.
        let windowRemains = [settingsWindow, galleryWindow, importWindow, photosMigrationWindow, bulkImportWindow].contains { other in
            guard let other, other !== window else { return false }
            return other.isVisible || other.isMiniaturized
        }
        if !windowRemains {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: - Main menu (shown only while a window gives the app a Dock icon)

    private static func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()
        @discardableResult
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem()
            holder.submenu = menu
            mainMenu.addItem(holder)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }

        submenu("Immich Desktop", [
            item("About Immich Desktop", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Settings…", #selector(AppDelegate.openSettings), ","),
            .separator(),
            item("Hide Immich Desktop", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Immich Desktop", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("File", [
            item("Import from Device…", #selector(AppDelegate.openImport), "i"),
            item("Move Photos Library…", #selector(AppDelegate.openPhotosMigration)),
            item("Bulk Import…", #selector(AppDelegate.openBulkImport), "i", [.command, .shift]),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        // Without an Edit menu, text fields get no Cut/Copy/Paste key equivalents.
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        NSApp.windowsMenu = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        return mainMenu
    }

    // MARK: - Version

    /// Marketing version + build number (CFBundleShortVersionString / CFBundleVersion,
    /// set via MARKETING_VERSION / CURRENT_PROJECT_VERSION in project.yml).
    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (\(build))"
    }
}
