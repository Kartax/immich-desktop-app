import Foundation

/// Takeout zips are handled with the system's own `ditto` and `unzip`. Foundation has
/// no zip reader, Apple Archive does not read zip files, and both tools run as
/// children of the sandboxed app, inheriting its file access. Zip64 and UTF-8 names,
/// which Takeout archives use, work out of the box.
enum ZipTool {
    enum ZipError: Error, LocalizedError {
        case failed(String)
        case notEnoughSpace(needed: Int64, available: Int64)
        var errorDescription: String? {
            switch self {
            case .failed(let message): return message
            case .notEnoughSpace(let needed, let available):
                let format = ByteCountFormatter()
                return "Not enough free disk space to extract this zip: about \(format.string(fromByteCount: needed)) needed, \(format.string(fromByteCount: available)) free."
            }
        }
    }

    /// Extracts `zip` into the (new) folder `destination`, one archive at a time.
    static func extract(zip: URL, to destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let size = Int64((try? zip.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if let free = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < size + size / 10 {
            throw ZipError.notEnoughSpace(needed: size + size / 10, available: free)
        }
        let output = try await run("/usr/bin/ditto", ["-x", "-k", zip.path, destination.path])
        if output.status != 0 {
            throw ZipError.failed("Extracting \(zip.lastPathComponent) failed (ditto exit \(output.status)). "
                + output.errorText + " Extract the zip in Finder and import the Takeout folder instead.")
        }
    }

    /// Entry paths of a zip, without extracting it.
    static func listEntries(zip: URL) async throws -> [String] {
        let output = try await run("/usr/bin/unzip", ["-Z", "-1", zip.path])
        guard output.status == 0 else {
            throw ZipError.failed("Listing \(zip.lastPathComponent) failed (unzip exit \(output.status)). " + output.errorText)
        }
        return String(decoding: output.standardOutput, as: UTF8.self)
            .split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/") }
    }

    struct Output {
        let status: Int32
        let standardOutput: Data
        let standardError: Data
        var errorText: String {
            String(decoding: standardError.suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) async throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        // Drain both pipes concurrently, or a chatty child blocks on a full pipe.
        let outTask = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }
        let errTask = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try process.run()
                    // Only the child may hold the write ends, so the readers see EOF.
                    try? out.fileHandleForWriting.close()
                    try? err.fileHandleForWriting.close()
                } catch {
                    try? out.fileHandleForWriting.close()
                    try? err.fileHandleForWriting.close()
                    continuation.resume(throwing: ZipError.failed("Could not start \(executable): \(error.localizedDescription)"))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        return Output(status: status, standardOutput: await outTask.value, standardError: await errTask.value)
    }
}
