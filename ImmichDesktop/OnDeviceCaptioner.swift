import Foundation
import ImageIO
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Describes a photo with Apple's on-device model, so images never leave the Mac.
/// Needs macOS 27 (image input) and Apple Intelligence turned on.
enum OnDeviceCaptioner {
    enum Status: Equatable {
        case available
        case unsupportedOS
        case unavailable(String)
    }

    static var status: Status {
        #if canImport(FoundationModels)
        guard #available(macOS 27, *) else { return .unsupportedOS }
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return model.capabilities.contains(.vision)
                ? .available : .unavailable("This Mac's model can't read images.")
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable("Turn on Apple Intelligence in System Settings.")
        case .unavailable(.modelNotReady):
            return .unavailable("Apple Intelligence is still downloading its model.")
        case .unavailable(.deviceNotEligible):
            return .unavailable("This Mac doesn't support Apple Intelligence.")
        case .unavailable:
            return .unavailable("Apple Intelligence isn't available.")
        }
        #else
        return .unsupportedOS
        #endif
    }

    /// nil unless the model can be used right now.
    static var describe: ((Data) async throws -> String)? {
        #if canImport(FoundationModels)
        guard #available(macOS 27, *), status == .available else { return nil }
        return { try await caption(imageData: $0) }
        #else
        return nil
        #endif
    }

    static let instructions = """
        You write descriptions of photos for a personal photo library, so they can be found by search. \
        Describe the main subject, the setting and what is happening in one or two plain sentences, \
        at most 40 words. Mention notable objects, animals, places, weather or time of day when visible. \
        Never guess who a person is or invent names. Do not start with "This image" or "The photo". \
        Reply with the description only.
        """

    #if canImport(FoundationModels)
    @available(macOS 27, *)
    private static func caption(imageData: Data) async throws -> String {
        let image = try downscaled(imageData)
        // A fresh session per photo keeps earlier photos out of the context.
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(
            to: Prompt {
                "Describe this photo."
                Attachment(image)
            },
            options: GenerationOptions(temperature: 0.3))
        return response.content
    }
    #endif

    /// Applies the EXIF orientation and caps the long edge, which is all the
    /// model needs and keeps memory flat across a long batch.
    static func downscaled(_ data: Data, maxPixels: Int = 1024) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }
}
