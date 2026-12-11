import AppKit
import SwiftUI

/// Shared between the folder panel's options view and its completion handler.
@MainActor
@Observable
final class ExportOptionsModel {
    var options: ExportOptions

    init(options: ExportOptions = .load()) {
        self.options = options
    }
}

/// Options shown below the destination folder panel of a Download.
struct ExportOptionsView: View {
    @Bindable var model: ExportOptionsModel

    var body: some View {
        Form {
            Picker("Version:", selection: $model.options.version) {
                Text("Original").tag(ExportOptions.Version.original)
                Text("Edited").tag(ExportOptions.Version.edited)
            }
            .help("Edited applies crops and other edits made in Immich. Photos without edits are the same either way.")

            Picker("Format:", selection: $model.options.format) {
                Text("Keep original format").tag(ExportOptions.Format.original)
                Text("JPEG").tag(ExportOptions.Format.jpeg)
                Text("HEIC").tag(ExportOptions.Format.heic)
                Text("PNG").tag(ExportOptions.Format.png)
            }

            if model.options.format == .jpeg || model.options.format == .heic
                || (model.options.format == .original && model.options.maxPixelSize != nil) {
                LabeledContent("Quality:") {
                    HStack {
                        Slider(value: $model.options.quality, in: 0.5...1.0)
                            .frame(width: 160)
                        Text("\(Int((model.options.quality * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }

            Picker("Size:", selection: $model.options.maxPixelSize) {
                ForEach(ExportOptions.sizeChoices, id: \.self) { size in
                    Text(size.map { "Longest edge \($0) px" } ?? "Full size").tag(size)
                }
            }

            Toggle("Remove location", isOn: $model.options.removeLocation)

            Picker("File names:", selection: $model.options.naming) {
                Text("Original name").tag(ExportOptions.Naming.original)
                Text("Date taken").tag(ExportOptions.Naming.dateTaken)
                Text("Sequence").tag(ExportOptions.Naming.sequence)
            }
            if model.options.naming == .sequence {
                TextField("Prefix:", text: $model.options.sequencePrefix)
                    .frame(width: 220)
            }

            Text("Videos keep their format and size.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(width: 420)
    }

    /// Hosts the view as an `NSOpenPanel` accessory with a fixed fitting size.
    static func accessory(for model: ExportOptionsModel) -> NSView {
        let host = NSHostingView(rootView: ExportOptionsView(model: model))
        host.sizingOptions = [.intrinsicContentSize]
        host.frame.size = host.fittingSize
        return host
    }
}
