import Foundation

/// A minimal Model Context Protocol server: JSON-RPC 2.0, one message per line,
/// tools only. Transport-agnostic, so stdio and any other transport share it.
struct MCPTool {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    let readOnly: Bool
    let run: (MCPArguments) async throws -> [MCPContent]
}

enum MCPContent {
    case text(String)
    case image(Data, mimeType: String)

    var json: [String: Any] {
        switch self {
        case .text(let text): return ["type": "text", "text": text]
        case .image(let data, let mimeType):
            return ["type": "image", "data": data.base64EncodedString(), "mimeType": mimeType]
        }
    }
}

/// An error whose message is shown to the model as the tool result.
struct MCPToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct MCPArguments {
    let values: [String: Any]

    func string(_ key: String) -> String? {
        guard let value = values[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = string(key) else { throw MCPToolError("Missing required argument \"\(key)\".") }
        return value
    }

    func strings(_ key: String) -> [String] {
        if let list = values[key] as? [Any] {
            return list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return string(key).map { [$0] } ?? []
    }

    func requiredStrings(_ key: String, max: Int) throws -> [String] {
        let list = strings(key)
        guard !list.isEmpty else { throw MCPToolError("Missing required argument \"\(key)\".") }
        guard list.count <= max else { throw MCPToolError("At most \(max) items in \"\(key)\" per call.") }
        return list
    }

    func int(_ key: String) -> Int? {
        if let number = values[key] as? NSNumber, !(values[key] is Bool) { return number.intValue }
        if let text = values[key] as? String { return Int(text) }
        return nil
    }

    func double(_ key: String) -> Double? {
        if let number = values[key] as? NSNumber, !(values[key] is Bool) { return number.doubleValue }
        if let text = values[key] as? String { return Double(text) }
        return nil
    }

    func bool(_ key: String) -> Bool? {
        if let flag = values[key] as? Bool { return flag }
        if let text = values[key] as? String { return ["true", "yes", "1"].contains(text.lowercased()) }
        return nil
    }
}

final class MCPServer {
    /// Newest first; an unknown requested version is answered with the newest.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    let name: String
    let version: String
    let instructions: String?
    let tools: [MCPTool]

    init(name: String, version: String, instructions: String? = nil, tools: [MCPTool]) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.tools = tools
    }

    /// One incoming line to its response line, or nil for notifications and responses.
    func handle(line: Data) async -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: line) else {
            return encode(Self.error(id: NSNull(), code: -32700, message: "Parse error"))
        }
        if let batch = message as? [Any] {
            var replies: [[String: Any]] = []
            for item in batch {
                if let reply = await handle(item) { replies.append(reply) }
            }
            return replies.isEmpty ? nil : encode(replies)
        }
        return await handle(message).flatMap(encode)
    }

    func handle(_ message: Any) async -> [String: Any]? {
        guard let object = message as? [String: Any], let method = object["method"] as? String else {
            // A response to something we never sent, or not JSON-RPC at all.
            if let object = message as? [String: Any], object["result"] != nil || object["error"] != nil { return nil }
            return Self.error(id: NSNull(), code: -32600, message: "Invalid request")
        }
        guard let id = object["id"], !(id is NSNull) else { return nil } // notification
        let params = object["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let version = requested.flatMap { Self.protocolVersions.contains($0) ? $0 : nil }
                ?? Self.protocolVersions[0]
            var result: [String: Any] = [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": name, "version": self.version],
            ]
            if let instructions { result["instructions"] = instructions }
            return Self.result(id: id, result)
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "inputSchema": tool.inputSchema,
                    "annotations": ["readOnlyHint": tool.readOnly, "destructiveHint": false],
                ] as [String: Any]
            }])
        case "tools/call":
            guard let name = params["name"] as? String, let tool = tools.first(where: { $0.name == name }) else {
                return Self.error(id: id, code: -32602, message: "Unknown tool")
            }
            let arguments = MCPArguments(values: params["arguments"] as? [String: Any] ?? [:])
            do {
                let content = try await tool.run(arguments)
                return Self.result(id: id, ["content": content.map(\.json), "isError": false])
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return Self.result(id: id, ["content": [MCPContent.text(message).json], "isError": true])
            }
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func encode(_ value: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
    }
}
