import Foundation

// MCP over stdio: one JSON-RPC message per line on stdin, replies on stdout.
// stdout carries only protocol messages; diagnostics go to stderr.
setvbuf(stdout, nil, _IOFBF, 1 << 16)

let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
let server = MCPServer(name: "immich-desktop", version: version,
                       instructions: ImmichTools.instructions, tools: ImmichTools.all())

while let line = readLine(strippingNewline: true) {
    guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
    guard let reply = await server.handle(line: Data(line.utf8)) else { continue }
    FileHandle.standardOutput.write(reply + Data("\n".utf8))
}
