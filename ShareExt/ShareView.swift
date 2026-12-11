import SwiftUI

struct ShareView: View {
    @ObservedObject var model: ShareModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add to Immich").font(.headline)
            content
            Spacer(minLength: 0)
            HStack {
                Spacer()
                switch model.phase {
                case .finished:
                    Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
                case .notConfigured:
                    Button("Close") { model.close() }.keyboardShortcut(.defaultAction)
                case .uploading:
                    Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction)
                default:
                    Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction)
                    Button("Upload") { model.upload() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.phase != .ready)
                }
            }
        }
        .padding(20)
        .frame(width: 360, height: 240)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .notConfigured:
            Text("Immich Desktop is not set up yet. Open Immich Desktop from the menu bar and enter your server URL and API key, then try again.")
                .fixedSize(horizontal: false, vertical: true)
        case .loading:
            HStack { ProgressView().controlSize(.small); Text("Reading shared items…") }
        case .ready:
            Text(model.itemCount == 1 ? "1 photo or video" : "\(model.itemCount) photos and videos")
            Picker("Album", selection: $model.albumID) {
                Text("None").tag(String?.none)
                ForEach(model.albums) { Text($0.albumName).tag(String?.some($0.id)) }
            }
        case .uploading(let done, let total):
            ProgressView(value: Double(done), total: Double(max(total, 1)))
            Text("Uploading \(min(done + 1, total)) of \(total)…")
        case .finished:
            VStack(alignment: .leading, spacing: 6) {
                if model.uploaded > 0 { Label("\(model.uploaded) uploaded", systemImage: "checkmark.circle") }
                if model.existing > 0 { Label("\(model.existing) already in library", systemImage: "equal.circle") }
                if !model.failures.isEmpty {
                    Label("\(model.failures.count) failed", systemImage: "exclamationmark.triangle")
                    ScrollView {
                        Text(model.failures.joined(separator: "\n"))
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 70)
                }
                if let note = model.albumNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
