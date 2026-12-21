import SwiftUI
import AppKit
import Observation

@main
struct ImmichDesktopApp {
    @MainActor static func main() {
        // AppKit owns the menu and window lifecycle; SwiftUI is hosted in the windows.
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var galleryWindow: NSWindow?
    private let downloadBatch = DownloadBatch()
    private let copyBatch = CopyBatch()
    private let deletionBatch = DeletionBatch()
    private let uploadBatch = UploadBatch()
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

    func applicationWillFinishLaunching(_ notification: Notification) {
        setupMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()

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
        } else {
            // Nothing set up yet — bring the settings window up so the app is usable.
            showSettings()
        }

        // Begin polling server reachability and checking for newer releases, then
        // reflect both states on the status item.
        ConnectionMonitor.shared.start()
        UpdateChecker.shared.start()
        trackStatusState()
        trackDeletionState()
        trackUploadState()
        trackUploadCompletions()
    }

    /// Window closure only changes foreground presence; the app and its batches stay alive.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag { return true }
        if let window = galleryWindow ?? settingsWindow {
            bringForward(window)
        }
        return false
    }

    // MARK: - Main menu

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        func addMenu(_ title: String) -> NSMenu {
            let item = mainMenu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }

        let appMenu = addMenu("Immich Desktop")
        appMenu.addItem(withTitle: "About Immich Desktop",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "").target = NSApp
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
            .target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Immich Desktop", action: #selector(quit), keyEquivalent: "q")
            .target = self

        let fileMenu = addMenu("File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)),
                         keyEquivalent: "w")

        // Untargeted editing commands follow AppKit's responder chain. They never
        // route to the Gallery Asset copy button, even when the Gallery is open.
        let editMenu = addMenu("Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector("redo:"), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)),
                         keyEquivalent: "a")

        let windowMenu = addMenu("Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        NSApp.mainMenu = mainMenu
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
        menu.addItem(withTitle: "Open Settings…", action: #selector(openSettings), keyEquivalent: "")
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
        Task { @MainActor in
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

    // MARK: - AppKit-hosted windows

    private func showSettings() {
        if let settingsWindow {
            bringForward(settingsWindow)
            return
        }

        let size = NSSize(width: 500, height: 780)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let content = ContentView(deletionBatch: deletionBatch,
                                  onClose: { [weak window] in window?.close() })
            .frame(width: size.width, height: size.height)
        window.contentViewController = NSHostingController(rootView: content)
        window.title = "Immich Desktop"
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        settingsWindow = window
        bringForward(window)
    }

    private func showGallery() {
        if let galleryWindow {
            bringForward(galleryWindow)
            return
        }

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
        window.setContentSize(NSSize(width: 1000, height: 700))
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        galleryWindow = window
        bringForward(window)
    }

    private func bringForward(_ window: NSWindow) {
        updateWindowPresence()
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        // An explicit status-item command can arrive while another app is active
        // and hasn't yielded activation to this app.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func updateWindowPresence() {
        // The references represent open windows, not visible ones: minimizing or
        // hiding a window must not remove the app from the Dock or app switcher.
        let policy: NSApplication.ActivationPolicy =
            galleryWindow == nil && settingsWindow == nil ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === galleryWindow {
            galleryWindow = nil
        } else if window === settingsWindow {
            settingsWindow = nil
        } else {
            return
        }
        // Drop the hosted view without affecting the app-owned operation batches.
        window.contentViewController = nil
        // Let AppKit finish closing and recheck in case another window opens.
        Task { updateWindowPresence() }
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
