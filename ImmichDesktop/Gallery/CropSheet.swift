import SwiftUI

/// Draws a crop on the original as it was before Immich's edits and saves it as
/// a non-destructive crop edit. Rotations and mirrors already on the photo are
/// kept and applied after the crop, as Immich requires.
struct CropSheet: View {
    let asset: ImmichAsset
    let client: ImmichClient
    let onSaved: () -> Void
    let onCancel: () -> Void

    private enum Aspect: String, CaseIterable, Identifiable {
        case freeform = "Freeform", original = "Original", square = "Square"
        case fourThree = "4:3", threeFour = "3:4", threeTwo = "3:2", twoThree = "2:3"
        case sixteenNine = "16:9", nineSixteen = "9:16"
        var id: String { rawValue }

        func ratio(imageWidth: Int, imageHeight: Int) -> Double? {
            switch self {
            case .freeform: return nil
            case .original: return Double(imageWidth) / Double(imageHeight)
            case .square: return 1
            case .fourThree: return 4.0 / 3
            case .threeFour: return 3.0 / 4
            case .threeTwo: return 3.0 / 2
            case .twoThree: return 2.0 / 3
            case .sixteenNine: return 16.0 / 9
            case .nineSixteen: return 9.0 / 16
            }
        }
    }

    @State private var image: NSImage?
    @State private var size: (width: Int, height: Int)?
    /// The crop in original pixels.
    @State private var crop: CGRect = .zero
    @State private var dragStart: CGRect?
    @State private var aspect: Aspect = .freeform
    @State private var hasOtherEdits = false
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false

    private var pixelBounds: CGSize {
        CGSize(width: size?.width ?? 1, height: size?.height ?? 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Crop \(asset.originalFileName)").font(.headline)
            canvas
                .frame(minWidth: 640, idealWidth: 820, minHeight: 440, idealHeight: 560)
            if hasOtherEdits {
                Text("Shown before rotation and flipping; those stay applied after the crop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let saveError {
                Text(saveError).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Picker("Aspect", selection: $aspect) {
                    ForEach(Aspect.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                .disabled(size == nil)
                if let size {
                    let pixels = CropGeometry.pixelCrop(crop, imageWidth: size.width, imageHeight: size.height)
                    Text(pixels.map { "\($0.width) × \($0.height)" } ?? "\(size.width) × \(size.height)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset") {
                    aspect = .freeform
                    crop = CGRect(origin: .zero, size: pixelBounds)
                }
                .disabled(size == nil || saving)
                .help("Show the whole photo; saving removes the crop")
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Crop") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(size == nil || saving)
            }
        }
        .padding(20)
        .task { await load() }
        .onChange(of: aspect) { _, newValue in
            guard let size, let ratio = newValue.ratio(imageWidth: size.width, imageHeight: size.height) else { return }
            crop = CropGeometry.fitted(aspect: ratio, in: pixelBounds)
        }
    }

    @ViewBuilder private var canvas: some View {
        if let image, size != nil {
            GeometryReader { proxy in
                let frame = CropGeometry.fitted(aspect: pixelBounds.width / pixelBounds.height, in: proxy.size)
                let scale = frame.width / pixelBounds.width
                let shown = CGRect(x: frame.minX + crop.minX * scale, y: frame.minY + crop.minY * scale,
                                   width: crop.width * scale, height: crop.height * scale)
                ZStack(alignment: .topLeading) {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                    Path { path in
                        path.addRect(frame)
                        path.addRect(shown)
                    }
                    .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                    Rectangle()
                        .strokeBorder(.white, lineWidth: 1.5)
                        .overlay(thirds)
                        .contentShape(Rectangle())
                        .frame(width: shown.width, height: shown.height)
                        .offset(x: shown.minX, y: shown.minY)
                        .gesture(DragGesture(coordinateSpace: .named("crop")).onChanged { value in
                            let start = dragStart ?? crop
                            dragStart = start
                            crop = CropGeometry.move(start, by: CGSize(width: value.translation.width / scale,
                                                                       height: value.translation.height / scale),
                                                     in: pixelBounds)
                        }.onEnded { _ in dragStart = nil })
                    ForEach(CropGeometry.Corner.allCases, id: \.self) { corner in
                        handle(at: point(of: corner, in: shown))
                            .gesture(DragGesture(coordinateSpace: .named("crop")).onChanged { value in
                                let pixel = CGPoint(x: (value.location.x - frame.minX) / scale,
                                                    y: (value.location.y - frame.minY) / scale)
                                crop = CropGeometry.resize(
                                    crop, dragging: corner, to: pixel, in: pixelBounds,
                                    aspect: aspect.ratio(imageWidth: Int(pixelBounds.width), imageHeight: Int(pixelBounds.height)),
                                    minSide: max(16, 24 / scale))
                            })
                    }
                }
                .coordinateSpace(name: "crop")
            }
        } else if let loadError {
            ContentUnavailableView("Can't Crop This Photo", systemImage: "crop",
                                   description: Text(loadError))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var thirds: some View {
        GeometryReader { proxy in
            Path { path in
                for i in 1...2 {
                    let x = proxy.size.width * Double(i) / 3
                    let y = proxy.size.height * Double(i) / 3
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: proxy.size.height))
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: proxy.size.width, y: y))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }

    private func point(of corner: CropGeometry.Corner, in rect: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    private func handle(at point: CGPoint) -> some View {
        Circle()
            .fill(.white)
            .overlay(Circle().stroke(.black.opacity(0.4), lineWidth: 1))
            .frame(width: 14, height: 14)
            .padding(6)
            .contentShape(Circle())
            .offset(x: point.x - 13, y: point.y - 13)
    }

    private func load() async {
        guard let size = CropGeometry.originalSize(of: asset) else {
            loadError = "Immich hasn't reported this photo's size yet."
            return
        }
        do {
            async let preview = client.uneditedPreview(id: asset.id)
            async let current = client.edits(id: asset.id)
            let (data, edits) = try await (preview, current)
            guard let loaded = NSImage(data: data) else { throw URLError(.cannotDecodeContentData) }
            hasOtherEdits = edits.contains { $0.action != "crop" }
            self.size = size
            if let existing = edits.lazy.compactMap(\.cropRect).first {
                crop = CGRect(x: existing.x, y: existing.y, width: existing.width, height: existing.height)
            } else {
                crop = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            }
            image = loaded
        } catch {
            loadError = "Cropping needs an Immich server with photo editing (v2.5 or later). \(error.localizedDescription)"
        }
    }

    private func save() {
        guard let size else { return }
        saving = true
        saveError = nil
        let pixels = CropGeometry.pixelCrop(crop, imageWidth: size.width, imageHeight: size.height)
        Task {
            defer { saving = false }
            do {
                try await client.setCrop(id: asset.id, to: pixels)
                onSaved()
            } catch {
                saveError = "\(error.localizedDescription) Cropping needs the API key's asset.edit.create permission."
            }
        }
    }
}
