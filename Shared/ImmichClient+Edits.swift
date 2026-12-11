import Foundation

/// One step of Immich's non-destructive edit list (GET/PUT /assets/{id}/edits).
/// Parameters are numbers for crop and rotate and a string axis for mirror.
struct AssetEdit: Codable, Equatable {
    enum Value: Codable, Equatable {
        case number(Double), string(String)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) {
                self = .number(number)
            } else {
                self = .string(try container.decode(String.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            // Crop coordinates must be integers; whole numbers are written as such.
            case .number(let n) where n.rounded() == n && abs(n) < 1e15: try container.encode(Int(n))
            case .number(let n): try container.encode(n)
            case .string(let s): try container.encode(s)
            }
        }

        var number: Double? { if case .number(let n) = self { return n } else { return nil } }
    }

    let action: String
    let parameters: [String: Value]

    static func crop(_ rect: CropRect) -> AssetEdit {
        AssetEdit(action: "crop", parameters: [
            "x": .number(Double(rect.x)), "y": .number(Double(rect.y)),
            "width": .number(Double(rect.width)), "height": .number(Double(rect.height)),
        ])
    }

    var cropRect: CropRect? {
        guard action == "crop", let x = parameters["x"]?.number, let y = parameters["y"]?.number,
              let w = parameters["width"]?.number, let h = parameters["height"]?.number else { return nil }
        return CropRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h))
    }
}

/// A crop in pixels of the original as it is displayed before any edit (EXIF
/// orientation applied), which is the space Immich validates crops against.
struct CropRect: Equatable {
    var x: Int, y: Int, width: Int, height: Int
}

enum RequestRefused: Error, LocalizedError {
    case rejected(String)
    var errorDescription: String? {
        switch self { case .rejected(let message): return message }
    }
}

enum CropGeometry {
    /// The original's displayed size, as Immich computes it: EXIF size, with width
    /// and height swapped for orientations that turn the image a quarter.
    static func originalSize(of asset: ImmichAsset) -> (width: Int, height: Int)? {
        guard let w = asset.exifInfo?.exifImageWidth, let h = asset.exifInfo?.exifImageHeight,
              w >= 1, h >= 1 else { return nil }
        let quarterTurned = ["5", "6", "7", "8"].contains(asset.exifInfo?.orientation ?? "")
        return quarterTurned ? (Int(h), Int(w)) : (Int(w), Int(h))
    }

    /// Immich requires the crop to be the first edit; rotations and mirrors stay
    /// after it in their order. `nil` removes the crop.
    static func edits(_ edits: [AssetEdit], settingCrop crop: CropRect?) -> [AssetEdit] {
        var rest = edits.filter { $0.action != "crop" }
        if let crop { rest.insert(.crop(crop), at: 0) }
        return rest
    }

    /// Replaces any rotation with one of `angle` degrees, keeping a crop first.
    static func edits(_ edits: [AssetEdit], rotatedBy degrees: Int) -> [AssetEdit] {
        let current = edits.first { $0.action == "rotate" }?.parameters["angle"]?.number ?? 0
        let angle = ImmichClient.normalizedAngle(Int(current) + degrees)
        var result = edits.filter { $0.action != "rotate" }
        if angle != 0 { result.append(AssetEdit(action: "rotate", parameters: ["angle": .number(Double(angle))])) }
        return result
    }

    /// Rounds a crop to whole pixels inside the image; nil when it covers the whole image.
    static func pixelCrop(_ rect: CGRect, imageWidth: Int, imageHeight: Int) -> CropRect? {
        let x = min(max(0, Int(rect.minX.rounded())), imageWidth - 1)
        let y = min(max(0, Int(rect.minY.rounded())), imageHeight - 1)
        let w = min(max(1, Int(rect.width.rounded())), imageWidth - x)
        let h = min(max(1, Int(rect.height.rounded())), imageHeight - y)
        if x == 0, y == 0, w == imageWidth, h == imageHeight { return nil }
        return CropRect(x: x, y: y, width: w, height: h)
    }

    /// The largest rectangle of `aspect` (width / height) centred in `bounds`.
    static func fitted(aspect: Double, in bounds: CGSize) -> CGRect {
        var w = bounds.width
        var h = w / aspect
        if h > bounds.height {
            h = bounds.height
            w = h * aspect
        }
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    enum Corner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

    /// Drags `corner` of `rect` to `point`, keeping the opposite corner fixed, the
    /// rectangle inside `bounds`, at least `minSide` on each side and, when given,
    /// at `aspect` (width / height).
    static func resize(_ rect: CGRect, dragging corner: Corner, to point: CGPoint,
                       in bounds: CGSize, aspect: Double?, minSide: Double) -> CGRect {
        let right = corner == .topRight || corner == .bottomRight
        let bottom = corner == .bottomLeft || corner == .bottomRight
        let anchor = CGPoint(x: right ? rect.minX : rect.maxX, y: bottom ? rect.minY : rect.maxY)
        let maxW = right ? bounds.width - anchor.x : anchor.x
        let maxH = bottom ? bounds.height - anchor.y : anchor.y
        let px = min(max(point.x, 0), bounds.width)
        let py = min(max(point.y, 0), bounds.height)
        var w = right ? px - anchor.x : anchor.x - px
        var h = bottom ? py - anchor.y : anchor.y - py
        if let aspect {
            w = max(w, h * aspect)
            w = min(w, maxW, maxH * aspect)
            w = max(w, minSide * max(1, aspect))
            w = min(w, maxW, maxH * aspect)
            h = w / aspect
        } else {
            w = min(max(w, minSide), maxW)
            h = min(max(h, minSide), maxH)
        }
        return CGRect(x: right ? anchor.x : anchor.x - w, y: bottom ? anchor.y : anchor.y - h,
                      width: w, height: h)
    }

    /// Moves `rect` by `offset`, stopping at the edges of `bounds`.
    static func move(_ rect: CGRect, by offset: CGSize, in bounds: CGSize) -> CGRect {
        var moved = rect.offsetBy(dx: offset.width, dy: offset.height)
        moved.origin.x = min(max(0, moved.minX), bounds.width - rect.width)
        moved.origin.y = min(max(0, moved.minY), bounds.height - rect.height)
        return moved
    }
}

extension ImmichClient {
    func edits(id: String) async throws -> [AssetEdit] {
        struct Response: Decodable { let edits: [AssetEdit] }
        let (data, response) = try await session.data(for: request("assets/\(id)/edits"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Response.self, from: data).edits
    }

    /// Writes the whole edit list; an empty list removes every edit.
    func replaceEdits(id: String, with edits: [AssetEdit]) async throws {
        if edits.isEmpty {
            try await sendReportingErrors("assets/\(id)/edits", method: "DELETE", body: nil)
        } else {
            struct Body: Encodable { let edits: [AssetEdit] }
            try await sendReportingErrors("assets/\(id)/edits", method: "PUT",
                                          body: try JSONEncoder().encode(Body(edits: edits)))
        }
    }

    /// Turns the Asset by `degrees` clockwise through Immich's non-destructive
    /// edits (servers with the edits API only), keeping any crop or mirror.
    func rotate(id: String, by degrees: Int) async throws {
        try await replaceEdits(id: id, with: CropGeometry.edits(try await edits(id: id), rotatedBy: degrees))
    }

    /// Sets or, with nil, removes the crop, keeping rotations and mirrors.
    func setCrop(id: String, to crop: CropRect?) async throws {
        try await replaceEdits(id: id, with: CropGeometry.edits(try await edits(id: id), settingCrop: crop))
    }

    /// The preview of the original before Immich's edits, which crops are drawn on.
    func uneditedPreview(id: String) async throws -> Data {
        let (data, response) = try await session.data(
            for: request("assets/\(id)/thumbnail?size=preview&edited=false"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// Gives `targetID` the albums, favorite and shared links of `sourceID`.
    func copyAssetMetadata(from sourceID: String, to targetID: String) async throws {
        let body: [String: Any] = ["sourceId": sourceID, "targetId": targetID, "albums": true,
                                   "favorite": true, "sharedLinks": true, "sidecar": false, "stack": false]
        try await sendReportingErrors("assets/copy", method: "PUT",
                                      body: try JSONSerialization.data(withJSONObject: body))
    }

    /// Stacks the Assets; the first one is shown for the stack.
    func createStack(assetIDs: [String]) async throws {
        try await sendReportingErrors("stacks", method: "POST",
                                      body: try JSONSerialization.data(withJSONObject: ["assetIds": assetIDs]))
    }

    /// Like `send`, but returns the body and a refusal carries the server's own message.
    @discardableResult
    func sendReportingErrors(_ path: String, method: String, body: Data?) async throws -> Data {
        var req = request(path)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200...299).contains(code) else { return data }
        struct ServerError: Decodable { let message: String? }
        let message = (try? JSONDecoder().decode(ServerError.self, from: data))?.message
        throw RequestRefused.rejected("The server refused it (HTTP \(code))" + (message.map { ": \($0)" } ?? "."))
    }
}
