import XCTest

final class MCPServerTests: XCTestCase {
    private func server() -> MCPServer {
        MCPServer(name: "test", version: "1.0", instructions: "Use the tools.", tools: [
            MCPTool(name: "echo", description: "Echoes text.",
                    inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]],
                    readOnly: true,
                    run: { args in [.text(try args.requiredString("text"))] }),
            MCPTool(name: "picture", description: "An image.", inputSchema: ["type": "object"],
                    readOnly: false,
                    run: { _ in [.image(Data([0xFF, 0xD8]), mimeType: "image/jpeg")] }),
        ])
    }

    private func call(_ json: String) async throws -> [String: Any]? {
        guard let reply = await server().handle(line: Data(json.utf8)) else { return nil }
        return try JSONSerialization.jsonObject(with: reply) as? [String: Any]
    }

    func testInitializeEchoesKnownVersionAndAdvertisesTools() async throws {
        let reply = try await call(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        XCTAssertEqual(reply?["id"] as? Int, 1)
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "test")
        XCTAssertEqual(result["instructions"] as? String, "Use the tools.")
    }

    func testInitializeAnswersUnknownVersionWithNewest() async throws {
        let reply = try await call(#"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        XCTAssertEqual((reply?["result"] as? [String: Any])?["protocolVersion"] as? String,
                       MCPServer.protocolVersions[0])
        XCTAssertEqual(reply?["id"] as? String, "a")
    }

    func testNotificationsGetNoReply() async throws {
        let reply = try await call(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(reply)
    }

    func testToolsListCarriesSchemaAndReadOnlyHint() async throws {
        let reply = try await call(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools = try XCTUnwrap((reply?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["echo", "picture"])
        XCTAssertEqual((tools[0]["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        XCTAssertEqual((tools[1]["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, false)
        XCTAssertNotNil(tools[0]["inputSchema"] as? [String: Any])
    }

    func testToolCallReturnsTextAndImageContent() async throws {
        let text = try await call(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#)
        let textResult = try XCTUnwrap(text?["result"] as? [String: Any])
        XCTAssertEqual(textResult["isError"] as? Bool, false)
        XCTAssertEqual((textResult["content"] as? [[String: Any]])?.first?["text"] as? String, "hi")

        let image = try await call(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"picture"}}"#)
        let block = try XCTUnwrap(((image?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(block["type"] as? String, "image")
        XCTAssertEqual(block["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(block["data"] as? String, Data([0xFF, 0xD8]).base64EncodedString())
    }

    func testToolFailureIsAResultWithIsError() async throws {
        let reply = try await call(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo","arguments":{}}}"#)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual((result["content"] as? [[String: Any]])?.first?["text"] as? String,
                       "Missing required argument \"text\".")
    }

    func testProtocolErrors() async throws {
        let unknownTool = try await call(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"nope"}}"#)
        XCTAssertEqual((unknownTool?["error"] as? [String: Any])?["code"] as? Int, -32602)
        let unknownMethod = try await call(#"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#)
        XCTAssertEqual((unknownMethod?["error"] as? [String: Any])?["code"] as? Int, -32601)
        let garbage = try await call("not json")
        XCTAssertEqual((garbage?["error"] as? [String: Any])?["code"] as? Int, -32700)
        let stray = try await call(#"{"jsonrpc":"2.0","id":8,"result":{}}"#)
        XCTAssertNil(stray)
    }

    func testArgumentsAcceptStringsForNumbersAndSingleValuesForLists() {
        let args = MCPArguments(values: ["n": "5", "flag": "true", "ids": "abc", "list": ["a", " ", "b"], "b": true])
        XCTAssertEqual(args.int("n"), 5)
        XCTAssertEqual(args.bool("flag"), true)
        XCTAssertEqual(args.strings("ids"), ["abc"])
        XCTAssertEqual(args.strings("list"), ["a", "b"])
        XCTAssertNil(args.int("b"))
        XCTAssertThrowsError(try args.requiredStrings("list", max: 1))
    }
}
