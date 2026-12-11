import SwiftUI
import ImageCaptureCore

struct DeviceImportView: View {
    let model: DeviceImportModel
    let canStartOperation: () -> Bool

    @AppStorage("importHideAlreadyImported") private var hideImported = false
    @State private var deleteAfter = false
    @State private var confirmingDelete = false

    private var visible: [CameraEntry] {
        hideImported ? model.entries.filter { !$0.isImported } : model.entries
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 210)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, minHeight: 460)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: Binding(get: { model.selectedDevice.map(ObjectIdentifier.init) },
                                set: { id in model.select(model.devices.first { ObjectIdentifier($0) == id }) })) {
            Section("Devices") {
                ForEach(model.devices, id: \.self) { device in
                    Label(device.name ?? "Camera", systemImage: Self.symbol(for: device))
                        .tag(ObjectIdentifier(device))
                }
            }
        }
        .listStyle(.sidebar)
        .disabled(model.isImporting)
    }

    private static func symbol(for device: ICCameraDevice) -> String {
        let kind = device.productKind?.lowercased() ?? ""
        if kind.contains("iphone") { return "iphone" }
        if kind.contains("ipad") { return "ipad" }
        if device.mountPoint != nil { return "sdcard" }
        return "camera"
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        switch model.deviceState {
        case .none:
            placeholder("No Device Selected", "iphone.and.arrow.forward",
                        "Connect an iPhone, iPad, camera or SD card. Unlock iPhones and tap Trust when asked.")
        case .opening:
            ProgressView("Connecting…")
        case .restricted:
            placeholder("Device Is Locked", "lock", "Unlock the device and tap Trust to allow access to its photos.")
        case .failed(let message):
            placeholder("Could Not Open Device", "exclamationmark.triangle", message)
        case .loading, .ready:
            library
        }
    }

    private func placeholder(_ title: String, _ symbol: String, _ message: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(message))
    }

    private var library: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if model.entries.isEmpty {
                if model.deviceState == .loading { ProgressView("Reading photos…").frame(maxHeight: .infinity) }
                else { placeholder("No Photos or Videos", "photo.on.rectangle", "This device has nothing to import.") }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 6)], spacing: 6) {
                        ForEach(visible) { entry in
                            ThumbnailCell(entry: entry, model: model)
                        }
                    }
                    .padding(8)
                }
            }
            Divider()
            footer
        }
    }

    private var toolbar: some View {
        HStack {
            let newCount = model.entries.filter { !$0.isImported }.count
            Text("\(model.entries.count) items, \(newCount) new")
                .foregroundStyle(.secondary)
            if model.deviceState == .loading { ProgressView().controlSize(.small) }
            Spacer()
            Toggle("Hide already imported", isOn: $hideImported)
            Button("Select All") { model.selectAll(in: visible) }
            Button("Select New") { model.selectNew(in: visible) }
            Button("Deselect") { model.deselectAll() }
        }
        .disabled(model.isImporting)
        .padding(8)
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if model.isImporting {
                    ProgressView(value: progressValue)
                        .frame(width: 220)
                    Text(progressText).font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle("Delete from device after import", isOn: $deleteAfter)
                    if let message = model.resultMessage {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if model.isImporting {
                Button("Stop") { model.cancel() }
            } else {
                let count = model.selectedEntries.count
                Button(count == 0 ? "Import" : "Import \(count) Selected") {
                    if deleteAfter { confirmingDelete = true } else { begin() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(count == 0 || model.deviceState != .ready)
            }
        }
        .padding(8)
        .confirmationDialog("Delete originals from the device?", isPresented: $confirmingDelete) {
            Button("Import and Delete from Device", role: .destructive) { begin() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each file is deleted from the device only after it has uploaded to Immich successfully. Deleted files cannot be recovered from the device.")
        }
    }

    private func begin() {
        model.startImport(deleteAfter: deleteAfter, canStart: canStartOperation)
    }

    private var progressValue: Double? {
        if case .downloading(let done, let total) = model.phase, total > 0 { return Double(done) / Double(total) }
        return nil
    }

    private var progressText: String {
        switch model.phase {
        case .idle: return ""
        case .downloading(let done, let total): return "Copying from device: \(done) of \(total)"
        case .uploading: return model.uploadBatch.summary
        case .deleting: return "Deleting imported files from the device…"
        }
    }
}

private struct ThumbnailCell: View {
    let entry: CameraEntry
    let model: DeviceImportModel

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image = entry.thumbnail {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .overlay(alignment: .bottomLeading) {
            if entry.isVideo { Image(systemName: "video.fill").padding(4).foregroundStyle(.white).shadow(radius: 2) }
        }
        .overlay(alignment: .topTrailing) {
            if entry.isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .font(.title3)
                    .padding(4)
            } else if entry.isImported {
                Image(systemName: "checkmark.icloud")
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .padding(4)
            }
        }
        .overlay { if entry.isSelected { Rectangle().stroke(Color.accentColor, lineWidth: 3) } }
        .opacity(entry.isImported && !entry.isSelected ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture { if !model.isImporting { entry.isSelected.toggle() } }
        .help(entry.name)
        .accessibilityLabel(entry.name)
        .onAppear { model.wantThumbnail(entry) }
        .onDisappear { model.cancelThumbnail(entry) }
    }
}
