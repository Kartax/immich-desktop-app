import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How a Download batch writes each Asset. The default reproduces a plain
/// download: the untouched original under its own filename.
struct ExportOptions: Codable, Equatable {
    enum Version: String, Codable, CaseIterable {
        case original, edited
    }

    enum Format: String, Codable, CaseIterable {
        case original, jpeg, heic, png

        var type: UTType? {
            switch self {
            case .original: return nil
            case .jpeg: return .jpeg
            case .heic: return .heic
            case .png: return .png
            }
        }
    }

    enum Naming: String, Codable, CaseIterable {
        case original, dateTaken, sequence
    }

    var version: Version = .original
    var format: Format = .original
    /// Longest edge in pixels; nil keeps the full size. Images are never enlarged.
    var maxPixelSize: Int? = nil
    /// 0...1, for JPEG and HEIC.
    var quality: Double = 0.9
    var removeLocation = false
    var naming: Naming = .original
    var sequencePrefix = "Photo"

    static let sizeChoices: [Int?] = [nil, 4096, 2048, 1024]

    /// True when files are written exactly as the server sends them.
    var isPassthrough: Bool {
        format == .original && maxPixelSize == nil && !removeLocation
    }

    private static let defaultsKey = "exportOptions"

    static func load(from defaults: UserDefaults = .standard) -> ExportOptions {
        guard let data = defaults.data(forKey: defaultsKey),
              let options = try? JSONDecoder().decode(ExportOptions.self, from: data)
        else { return ExportOptions() }
        return options
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }
}

enum ExportNaming {
    /// The filename stem (no extension) an Asset is written under. Collisions are
    /// resolved later by numbering, the same as for plain downloads.
    static func stem(for asset: ImmichAsset, options: ExportOptions,
                     index: Int, count: Int) -> String {
        switch options.naming {
        case .original:
            return originalStem(asset.originalFileName)
        case .dateTaken:
            guard let date = dateTaken(asset) else { return originalStem(asset.originalFileName) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            // localDateTime is the wall-clock time encoded as UTC, so format in UTC.
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            return formatter.string(from: date)
        case .sequence:
            let digits = max(3, String(count).count)
            let number = String(format: "%0\(digits)d", index + 1)
            let prefix = sanitized(options.sequencePrefix)
            return prefix.isEmpty ? number : "\(prefix) \(number)"
        }
    }

    /// The extension of the file the server sent: an edited image can be a JPEG
    /// even when the original was HEIC or RAW.
    static func downloadedExtension(originalFileName: String, suggestedFilename: String?) -> String {
        let original = (originalFileName as NSString).pathExtension
        guard let suggested = suggestedFilename.map({ ($0 as NSString).pathExtension }),
              !suggested.isEmpty,
              suggested.lowercased() != original.lowercased()
        else { return original }
        return suggested
    }

    static func fileName(stem: String, extension ext: String) -> String {
        ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    private static func originalStem(_ name: String) -> String {
        let last = URL(fileURLWithPath: name).lastPathComponent
        let stem = (last as NSString).deletingPathExtension
        return stem.isEmpty || stem == "." || stem == ".." ? "Asset" : stem
    }

    private static func sanitized(_ text: String) -> String {
        text.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func dateTaken(_ asset: ImmichAsset) -> Date? {
        for raw in [asset.localDateTime, asset.fileCreatedAt] {
            guard let raw, !raw.isEmpty else { continue }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: raw) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }
}

/// Converts, resizes and strips location from one downloaded file. Videos keep
/// their format and size; only their location can be removed.
enum ExportProcessor {
    enum ExportError: LocalizedError {
        case unreadableImage
        case cannotWrite(String)
        case locationNotRemovable(String)

        var errorDescription: String? {
            switch self {
            case .unreadableImage:
                return "The image could not be read for conversion."
            case .cannotWrite(let type):
                return "The image could not be written as \(type)."
            case .locationNotRemovable(let ext):
                return "Location can't be removed from .\(ext) files without converting them. Choose JPEG, HEIC or PNG."
            }
        }
    }

    /// Returns the processed file and its extension. The result is `input` itself
    /// when nothing needs changing; otherwise a new file in `workDirectory`.
    static func process(_ input: URL, fileExtension: String, isVideo: Bool,
                        options: ExportOptions,
                        workDirectory: URL) async throws -> (url: URL, fileExtension: String) {
        if options.isPassthrough { return (input, fileExtension) }
        if isVideo {
            guard options.removeLocation else { return (input, fileExtension) }
            return (try await removeVideoLocation(input, fileExtension: fileExtension,
                                                  workDirectory: workDirectory),
                    fileExtension)
        }
        let result = try processImage(input, fileExtension: fileExtension, options: options,
                                      workDirectory: workDirectory)
        // Never hand over a file that still says where it was taken when asked not to.
        if options.removeLocation, containsLocation(result.url) {
            if result.url != input { try? FileManager.default.removeItem(at: result.url) }
            throw ExportError.locationNotRemovable(result.fileExtension)
        }
        return result
    }

    /// GPS in the EXIF block or anywhere in the XMP.
    static func containsLocation(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { return false }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        if let gps = properties?[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty {
            return true
        }
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return false }
        var found = false
        CGImageMetadataEnumerateTagsUsingBlock(
            metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { _, tag in
            if (CGImageMetadataTagCopyName(tag) as String?)?.hasPrefix("GPS") == true { found = true }
            return !found
        }
        return found
    }

    static func processImage(_ input: URL, fileExtension: String, options: ExportOptions,
                             workDirectory: URL) throws -> (url: URL, fileExtension: String) {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let sourceTypeID = CGImageSourceGetType(source) as String?,
              CGImageSourceGetCount(source) > 0
        else { throw ExportError.unreadableImage }
        let sourceType = UTType(sourceTypeID)
        let writable = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])

        // Animated images keep every frame only when left in their own format.
        if options.format == .original, CGImageSourceGetCount(source) > 1, !options.removeLocation {
            return (input, fileExtension)
        }

        let targetType: UTType
        let targetExtension: String
        if let type = options.format.type {
            targetType = type
            targetExtension = type == .jpeg ? "jpg" : (type.preferredFilenameExtension ?? fileExtension)
        } else if let sourceType, writable.contains(sourceType.identifier),
                  !sourceType.conforms(to: .rawImage) {
            targetType = sourceType
            targetExtension = fileExtension
        } else if options.maxPixelSize != nil, !options.removeLocation {
            // A RAW original can't be written back as RAW; a smaller copy is a JPEG.
            targetType = .jpeg
            targetExtension = "jpg"
        } else {
            throw ExportError.locationNotRemovable(fileExtension.isEmpty ? "raw" : fileExtension)
        }

        let output = workDirectory.appendingPathComponent("export-\(UUID().uuidString)")
            .appendingPathExtension(targetExtension)
        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let shrink = options.maxPixelSize.map { max(width, height) > $0 } ?? false

        // Lossless path: same format, same size, only the location removed.
        if targetType == sourceType, !shrink, options.format == .original {
            guard let destination = CGImageDestinationCreateWithURL(
                output as CFURL, targetType.identifier as CFString, 1, nil)
            else { throw ExportError.cannotWrite(targetExtension.uppercased()) }
            let copyOptions: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: true]
            if CGImageDestinationCopyImageSource(destination, source, copyOptions as CFDictionary, nil),
               !containsLocation(output) {
                return (output, targetExtension)
            }
            // HEIC reports success but keeps the GPS, and some formats have no
            // lossless metadata rewrite at all: re-encode at the highest quality.
            try? FileManager.default.removeItem(at: output)
            return try reencode(source: source, properties: properties, to: output,
                                type: targetType, ext: targetExtension,
                                options: options, quality: 1.0, maxPixel: nil)
        }

        properties.removeValue(forKey: kCGImagePropertyPixelWidth)
        properties.removeValue(forKey: kCGImagePropertyPixelHeight)
        return try reencode(source: source, properties: properties, to: output,
                            type: targetType, ext: targetExtension, options: options,
                            quality: options.quality, maxPixel: shrink ? options.maxPixelSize : nil)
    }

    private static func reencode(source: CGImageSource, properties: [CFString: Any], to output: URL,
                                 type: UTType, ext: String, options: ExportOptions,
                                 quality: Double, maxPixel: Int?) throws -> (url: URL, fileExtension: String) {
        guard let destination = CGImageDestinationCreateWithURL(
            output as CFURL, type.identifier as CFString, 1, nil)
        else { throw ExportError.cannotWrite(ext.uppercased()) }

        var properties = properties
        if options.removeLocation {
            properties[kCGImagePropertyGPSDictionary] = kCFNull
        }
        if type != .png {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }

        if let maxPixel {
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
            else { throw ExportError.unreadableImage }
            // The thumbnail is already turned upright.
            properties[kCGImagePropertyOrientation] = 1
            if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                properties[kCGImagePropertyTIFFDictionary] = tiff
            }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        } else {
            CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: output)
            throw ExportError.cannotWrite(ext.uppercased())
        }
        if options.removeLocation {
            try stripXMPLocation(output, type: type, ext: ext)
        }
        return (output, ext)
    }

    /// Setting the GPS dictionary to null drops the EXIF block, but a copy of the
    /// position can survive in XMP. Rewrite the metadata without it.
    private static func stripXMPLocation(_ url: URL, type: UTType, ext: String) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let mutable = CGImageMetadataCreateMutableCopy(metadata)
        else { return }
        var found = false
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, tag in
            let prefix = CGImageMetadataTagCopyPrefix(tag) as String?
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            if prefix == "exif", name.hasPrefix("GPS") {
                CGImageMetadataRemoveTagWithPath(mutable, nil, path)
                found = true
            }
            return true
        }
        guard found else { return }
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent("xmp-\(UUID().uuidString)").appendingPathExtension(ext)
        guard let destination = CGImageDestinationCreateWithURL(
            temp as CFURL, type.identifier as CFString, 1, nil)
        else { throw ExportError.cannotWrite(ext.uppercased()) }
        let copyOptions: [CFString: Any] = [kCGImageDestinationMetadata: mutable,
                                            kCGImageDestinationMergeMetadata: false,
                                            kCGImageMetadataShouldExcludeGPS: true]
        guard CGImageDestinationCopyImageSource(destination, source, copyOptions as CFDictionary, nil),
              !containsLocation(temp) else {
            // No working lossless rewrite for this format; the caller's final check
            // refuses the file if location is still in it.
            try? FileManager.default.removeItem(at: temp)
            return
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
    }

    private static func removeVideoLocation(_ input: URL, fileExtension: String,
                                            workDirectory: URL) async throws -> URL {
        let fileType: AVFileType
        switch fileExtension.lowercased() {
        case "mov": fileType = .mov
        case "mp4": fileType = .mp4
        case "m4v": fileType = .m4v
        default: throw ExportError.locationNotRemovable(fileExtension)
        }
        // AVFoundation picks the container by type and needs the right extension.
        let typedInput = workDirectory.appendingPathComponent("in-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        try FileManager.default.moveItem(at: input, to: typedInput)
        defer { try? FileManager.default.moveItem(at: typedInput, to: input) }

        let output = workDirectory.appendingPathComponent("export-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        let asset = AVURLAsset(url: typedInput)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough)
        else { throw ExportError.locationNotRemovable(fileExtension) }
        session.outputURL = output
        session.outputFileType = fileType
        // Drops location and other identifying metadata.
        session.metadataItemFilter = .forSharing()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            session.cancelExport()
        }
        try Task.checkCancellation()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw session.error ?? ExportError.locationNotRemovable(fileExtension)
        }
        return output
    }
}
