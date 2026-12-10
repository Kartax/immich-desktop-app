import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct BulkImportView: View {
    let importer: BulkImporter

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !AppConfig.isConfigured {
                Text("Set up the server connection in Settings before importing.")
                    .foregroundStyle(.secondary)
            } else {
                switch importer.phase {
                case .setup: SetupPane(importer: importer)
                case .running, .pausing, .paused: ProgressPane(importer: importer)
                case .finished: FinishedPane(importer: importer)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 520, alignment: .topLeading)
        .onAppear { importer.refreshPermissionNotice(); importer.refreshResumableJobs() }
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

// MARK: - Setup

private struct SetupPane: View {
    let importer: BulkImporter

    var body: some View {
        @Bindable var importer = importer
        Text("Bulk Import").font(.title2.bold())
        Text("Upload folders of photos and videos, or a Google Takeout export, to your Immich server. Files already on the server are detected by checksum and not uploaded twice.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

        ForEach(importer.resumableJobs) { job in
            HStack {
                VStack(alignment: .leading) {
                    Text("Unfinished import").bold()
                    Text("\(job.sources.count) source\(job.sources.count == 1 ? "" : "s"), started \(job.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Discard") { importer.discard(job: job) }
                Button("Resume") { importer.resume(job: job) }.buttonStyle(.borderedProminent)
            }
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        if let error = importer.errorMessage { Text(error).foregroundStyle(.red) }

        HStack {
            Button("Add Folders…") { pick(folders: true) }
            Button("Add Takeout Zips…") { pick(folders: false) }
            Spacer()
        }
        Text("A Google Takeout export can be added as its extracted \"Takeout\" folder, or as the .zip files. Zips are extracted one at a time into a temporary folder that is deleted after each zip is imported. A photo's JSON file is looked up in the same zip, so keep a zip's contents together.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

        List {
            ForEach(importer.sources) { source in
                HStack(alignment: .top) {
                    Image(systemName: source.kind == .zip ? "doc.zipper" : "folder")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.url.lastPathComponent).lineLimit(1)
                        if source.scanning {
                            Text(source.kind == .zip ? "Listing…" : "Scanning… \(source.scannedSoFar) files")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if let error = source.error {
                            Text(error).font(.caption).foregroundStyle(.red)
                        } else if let summary = source.summary {
                            Text("\(summary.fileCount) files, \(formatBytes(summary.totalBytes))\(summary.isEstimate ? " (zip size)" : "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button { importer.removeSource(source.id) } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless)
                }
            }
        }
        .frame(minHeight: 120)

        if !importer.sources.isEmpty { SummaryCard(totals: importer.previewTotals, scanning: importer.isScanning) }
        Toggle("Skip items trashed in Google Photos", isOn: $importer.skipTrashed)
        if let notice = importer.permissionNotice {
            Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
        }
        Spacer(minLength: 0)
        HStack {
            Spacer()
            Button("Start Import") { importer.startImport() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(!importer.canStart)
        }
    }

    private func pick(folders: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        if folders {
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.message = "Choose folders with photos and videos, or an extracted Google Takeout folder."
        } else {
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.allowedContentTypes = [.zip]
            panel.message = "Choose the Google Takeout .zip files."
        }
        guard panel.runModal() == .OK else { return }
        if folders { importer.addFolders(panel.urls) } else { importer.addZips(panel.urls) }
    }
}

private struct SummaryCard: View {
    let totals: BulkImporter.Summary
    let scanning: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(scanning ? "Summary so far" : "Summary").bold()
            Text("\(totals.fileCount) photos and videos, \(formatBytes(totals.totalBytes))\(totals.isEstimate ? " (zips counted by file size)" : "")")
            Text("\(totals.withMetadata) with Google Takeout metadata")
            if !totals.albums.isEmpty {
                let names = totals.albums.keys.sorted()
                Text("\(names.count) album\(names.count == 1 ? "" : "s") detected: \(names.prefix(6).joined(separator: ", "))\(names.count > 6 ? ", …" : "")")
                    .fixedSize(horizontal: false, vertical: true)
                if totals.isEstimate {
                    Text("Album names from zips are folder names here; the real titles are read during import.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Running

private struct ProgressPane: View {
    let importer: BulkImporter

    var body: some View {
        Text(importer.phase == .paused ? "Import paused" : "Importing").font(.title2.bold())
        ProgressView(value: Double(min(importer.liveProcessed, max(importer.totalFiles, 1))),
                     total: Double(max(importer.totalFiles, 1)))
        Text("\(importer.liveProcessed) of \(importer.totalFiles) files").monospacedDigit()
        if !importer.currentSource.isEmpty { Text("Source: \(importer.currentSource)").foregroundStyle(.secondary) }
        Text(importer.statusText).foregroundStyle(.secondary)
        if let name = importer.liveFilename { Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        Counters(importer: importer)
        if let error = importer.errorMessage { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        Spacer(minLength: 0)
        HStack {
            Button("Cancel Import", role: .destructive) { importer.cancel() }
            Spacer()
            switch importer.phase {
            case .running: Button("Pause") { importer.pause() }
            case .pausing: ProgressView().controlSize(.small)
            default: Button("Resume") { importer.resume() }.buttonStyle(.borderedProminent)
            }
        }
        Text("Progress is saved. You can close this window, or quit and resume later from Bulk Import.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct Counters: View {
    let importer: BulkImporter

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 2) {
            GridRow { Text("Uploaded"); Text("\(importer.newCount)").monospacedDigit() }
            GridRow { Text("Already in library"); Text("\(importer.existedCount)").monospacedDigit() }
            GridRow { Text("Skipped"); Text("\(importer.skippedCount)").monospacedDigit() }
            GridRow { Text("Failed"); Text("\(importer.failedCount)").monospacedDigit() }
            GridRow { Text("Warnings"); Text("\(importer.warningCount)").monospacedDigit() }
        }
    }
}

// MARK: - Finished

private struct FinishedPane: View {
    let importer: BulkImporter

    var body: some View {
        let report = importer.report
        Text(report?.cancelled == true ? "Import cancelled" : "Import finished").font(.title2.bold())
        Counters(importer: importer)
        if let report {
            if report.failures.isEmpty && report.warnings.isEmpty {
                Text("No failures.").foregroundStyle(.secondary)
            } else {
                List {
                    if !report.failures.isEmpty {
                        Section("Failed files (\(report.failures.count))") {
                            ForEach(report.failures.prefix(200)) { ReportRow(item: $0) }
                        }
                    }
                    if !report.warnings.isEmpty {
                        Section("Warnings (\(report.warnings.count))") {
                            ForEach(report.warnings.prefix(200)) { ReportRow(item: $0) }
                        }
                    }
                }
                if report.failures.count > 200 || report.warnings.count > 200 {
                    Text("The first 200 of each are shown. Export the report for the full list.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        Spacer(minLength: 0)
        HStack {
            Button("Export Report…") { export() }
            Spacer()
            Button("New Import") { importer.reset() }.buttonStyle(.borderedProminent)
        }
    }

    private func export() {
        guard let report = importer.report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Immich import report.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try report.text.write(to: url, atomically: true, encoding: .utf8) } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private struct ReportRow: View {
    let item: BulkReport.Item
    var body: some View {
        VStack(alignment: .leading) {
            Text(item.file).lineLimit(1).truncationMode(.middle)
            Text(item.reason).font(.caption).foregroundStyle(.secondary)
        }
    }
}
