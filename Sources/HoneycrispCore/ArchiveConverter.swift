import Foundation

private final class ProcessState: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var cancelled = false
    private var started = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() {
        lock.withLock {
            cancelled = true
            if started && process.isRunning { process.terminate() }
        }
    }
    func launch(_ continuation: CheckedContinuation<Int32, any Error>) {
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus) }
        do {
            try process.run()
            started = true
            lock.unlock()
        } catch { lock.unlock(); continuation.resume(throwing: error) }
    }
}

enum SystemProcess {
    static func run(_ executable: String, _ arguments: [String], cwd: URL, stdout destination: URL? = nil) async throws -> Data {
        let stdout = destination ?? cwd.appendingPathComponent(".stdout-\(UUID().uuidString)")
        let stderr = cwd.appendingPathComponent(".stderr-\(UUID().uuidString)")
        try Data().write(to: stdout, options: .withoutOverwriting)
        try Data().write(to: stderr, options: .withoutOverwriting)
        let outputHandle = try FileHandle(forWritingTo: stdout)
        let errorHandle = try FileHandle(forWritingTo: stderr)
        defer {
            try? outputHandle.close(); try? errorHandle.close()
            if destination == nil { try? FileManager.default.removeItem(at: stdout) }
            try? FileManager.default.removeItem(at: stderr)
        }
        let state = ProcessState()
        state.process.executableURL = URL(fileURLWithPath: executable)
        state.process.arguments = arguments
        state.process.currentDirectoryURL = cwd
        state.process.standardOutput = outputHandle
        state.process.standardError = errorHandle
        state.process.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { _, new in new }
        let status = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { state.launch($0) }
        } onCancel: { state.cancel() }
        if state.isCancelled { throw CancellationError() }
        try Task.checkCancellation()
        guard status == 0 else {
            let error = (try? String(contentsOf: stderr, encoding: .utf8)) ?? ""
            throw ConversionError.failed("Archive operation failed. " + String(error.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)))
        }
        if destination != nil { return Data() }
        let size = (try stdout.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard size <= 16_000_000 else { throw ConversionError.invalidInput("This archive has too many entries to inspect.") }
        return try Data(contentsOf: stdout)
    }
}

public struct ArchiveConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        if request.sources.count > 1 {
            return try await bundleMultiple(request, in: directory, progress: progress)
        }
        let category = FileCategory.detect(request.source)
        if request.format == .extract {
            guard category == .archive else { throw ConversionError.invalidInput("Choose a ZIP, TAR, or GZIP archive to extract.") }
            return [try await extract(request.source, in: directory, progress: progress)]
        }
        let source: URL
        if category == .archive {
            let staging = directory.appendingPathComponent(".unpacked-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            source = try await extract(request.source, in: staging) { progress($0 * 0.4) }
        } else { source = request.source }
        defer {
            if category == .archive { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        }
        let isDirectory = (try source.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
        let output: URL
        if request.format == .gzip && isDirectory {
            output = FileUtilities.uniqueURL(in: directory, name: request.source.deletingPathExtension().lastPathComponent + ".tar.gz")
        } else { output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory) }
        progress(0.45)
        switch request.format {
        case .zip:
            var arguments = ["-c", "-k", "--norsrc"]
            if isDirectory { arguments.append("--keepParent") }
            arguments.append(contentsOf: [source.path, output.path])
            _ = try await SystemProcess.run("/usr/bin/ditto", arguments, cwd: directory)
        case .tar:
            _ = try await SystemProcess.run("/usr/bin/tar", ["-cf", output.path, "-C", source.deletingLastPathComponent().path, "--", source.lastPathComponent], cwd: directory)
        case .gzip where isDirectory:
            _ = try await SystemProcess.run("/usr/bin/tar", ["-czf", output.path, "-C", source.deletingLastPathComponent().path, "--", source.lastPathComponent], cwd: directory)
        case .gzip:
            _ = try await SystemProcess.run("/usr/bin/gzip", ["-c", "--", source.path], cwd: directory, stdout: output)
        default: throw ConversionError.unsupported("Choose ZIP, TAR, or GZIP.")
        }
        progress(1)
        return [output]
    }

    private func extract(_ source: URL, in directory: URL, progress: @escaping ConversionProgress) async throws -> URL {
        let ext = source.pathExtension.lowercased()
        let isGzip = ["gz", "gzip", "tgz"].contains(ext)
        let isTarGzip = source.lastPathComponent.lowercased().hasSuffix(".tar.gz") || ext == "tgz"
        if isGzip && !isTarGzip {
            let output = FileUtilities.uniqueURL(in: directory, name: source.deletingPathExtension().lastPathComponent)
            _ = try await SystemProcess.run("/usr/bin/gzip", ["-dc", "--", source.path], cwd: directory, stdout: output)
            progress(1)
            return output
        }
        let listing = try await SystemProcess.run("/usr/bin/tar", ["-tf", source.path], cwd: directory)
        guard let names = String(data: listing, encoding: .utf8) else { throw ConversionError.invalidInput("This archive has unreadable file names.") }
        let entryNames = names.split(separator: "\n").map(String.init)
        try Self.validateEntryNames(entryNames)
        let details = try await SystemProcess.run("/usr/bin/tar", ["-tvf", source.path], cwd: directory)
        try Self.validateTarListingDetails(String(decoding: details, as: UTF8.self), expectedNames: entryNames)
        progress(0.25)
        var stem = source.deletingPathExtension().lastPathComponent
        if stem.hasSuffix(".tar") { stem = String(stem.dropLast(4)) }
        let output = FileUtilities.uniqueURL(in: directory, name: stem)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = try await SystemProcess.run("/usr/bin/tar", ["-xf", source.path, "-C", output.path, "--no-same-owner", "--no-same-permissions"], cwd: directory)
        progress(1)
        return output
    }

    private func bundleMultiple(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        guard request.format == .zip || request.format == .tar else {
            throw ConversionError.unsupported("Choose ZIP or TAR to archive multiple files.")
        }
        let manager = FileManager.default
        let staging = directory.appendingPathComponent(".bundle-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }

        var stagedNames: [String] = []
        for (index, source) in request.sources.enumerated() {
            try Task.checkCancellation()
            let dest = FileUtilities.uniqueURL(in: staging, name: source.lastPathComponent)
            let isDir = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if !isDir {
                do {
                    try manager.linkItem(at: source, to: dest)
                } catch {
                    try manager.copyItem(at: source, to: dest)
                }
            } else {
                try manager.copyItem(at: source, to: dest)
            }
            stagedNames.append(dest.lastPathComponent)
            progress(0.35 * Double(index + 1) / Double(request.sources.count))
        }

        let output = FileUtilities.outputURL(
            for: directory.appendingPathComponent("Archive"),
            format: request.format,
            in: directory
        )
        switch request.format {
        case .zip:
            _ = try await SystemProcess.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", staging.path, output.path], cwd: directory)
        case .tar:
            _ = try await SystemProcess.run("/usr/bin/tar", ["-cf", output.path, "-C", staging.path, "--"] + stagedNames, cwd: directory)
        default:
            throw ConversionError.unsupported("Choose ZIP or TAR to archive multiple files.")
        }
        progress(1)
        return [output]
    }

    public static func validateTarListingDetails(_ detailsOutput: String, expectedNames: [String]) throws {
        let lines = detailsOutput.split(separator: "\n").map(String.init)
        for line in lines {
            guard let modeChar = line.first, modeChar == "-" || modeChar == "d" else {
                throw ConversionError.unsupported("This archive contains symbolic links, hard links, or special files. Extract it with Finder or Archive Utility instead.")
            }
        }
        if lines.count == expectedNames.count {
            for (line, name) in zip(lines, expectedNames) {
                let normalizedName = name.hasSuffix("/") ? String(name.dropLast()) : name
                let endsWithExpected = line.hasSuffix(name) || line.hasSuffix(normalizedName)
                if !endsWithExpected && (line.contains("\(normalizedName) link to ") || line.contains("\(normalizedName) -> ")) {
                    throw ConversionError.unsupported("This archive contains symbolic or hard links. Extract it with Finder or Archive Utility instead.")
                }
            }
        }
    }

    public static func validateEntryNames(_ names: [String]) throws {
        for name in names {
            let normalized = name.replacingOccurrences(of: "\\", with: "/")
            guard !normalized.hasPrefix("/"), !normalized.split(separator: "/").contains(".."), !normalized.contains(":"), !normalized.contains("\0") else {
                throw ConversionError.invalidInput("This archive contains an unsafe path and was not extracted.")
            }
        }
    }
}
