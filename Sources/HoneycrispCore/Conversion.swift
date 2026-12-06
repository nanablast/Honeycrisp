import Foundation

public typealias ConversionProgress = @Sendable (Double) -> Void

public struct NormalizedCrop: Sendable, Equatable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double = 0, y: Double = 0, width: Double = 1, height: Double = 1) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var isValid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1.00001 && y + height <= 1.00001
    }
}

public enum VideoCodec: String, Sendable, CaseIterable { case h264, hevc }

public enum VideoResolution: String, Sendable, CaseIterable { case original, p1080, p720 }

public enum VideoFrameRate: String, Sendable, CaseIterable {
    case original, fps60, fps30, fps24

    public var targetFPS: Double? {
        switch self {
        case .original: nil
        case .fps60: 60
        case .fps30: 30
        case .fps24: 24
        }
    }

    public var label: String {
        switch self {
        case .original: "Keep original"
        case .fps60: "60 fps"
        case .fps30: "30 fps"
        case .fps24: "24 fps"
        }
    }
}

public struct ConversionOptions: Sendable {
    public var quality: Double = 0.82
    public var width: Int?
    public var height: Int?
    public var crop: NormalizedCrop?
    public var stripMetadata: Bool = false
    public var rotationDegrees: Int = 0
    public var flipHorizontal: Bool = false
    public var flipVertical: Bool = false
    public var trimStart: Double = 0
    public var trimEnd: Double?
    public var codec: VideoCodec = .h264
    public var videoResolution: VideoResolution = .original
    public var videoFrameRate: VideoFrameRate = .original
    public var pages: [Int]?
    public var pdfCompressionDPI: Int = 144
    public var pdfRotationDegrees: Int = 0
    public var gifFrameRate: Int = 12
    public var gifMaxDimension: Int = 720
    public init() {}
}

public struct ConversionRequest: Sendable {
    public var sources: [URL]
    public var format: OutputFormat
    public var tool: FileTool?
    public var options: ConversionOptions
    public var source: URL { sources[0] }

    public init(source: URL, format: OutputFormat, tool: FileTool? = nil, options: ConversionOptions = .init()) {
        self.sources = [source]; self.format = format; self.tool = tool; self.options = options
    }
    public init(sources: [URL], format: OutputFormat, tool: FileTool? = nil, options: ConversionOptions = .init()) {
        self.sources = sources; self.format = format; self.tool = tool; self.options = options
    }
}

public enum ConversionError: LocalizedError, Sendable {
    case invalidInput(String)
    case unsupported(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let message), .unsupported(let message), .failed(let message): message
        }
    }
}

public protocol ConversionEngine: Sendable {
    func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL]
}

public actor ConversionService {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress = { _ in }) async throws -> [URL] {
        guard !request.sources.isEmpty else { throw ConversionError.invalidInput("Choose a file first.") }
        for url in request.sources {
            guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
                throw ConversionError.invalidInput("The file \(url.lastPathComponent) is no longer available. Add it again.")
            }
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        progress(0.01)

        if request.sources.count > 1 && !isSingleOutputMultiSource(request) {
            let total = Double(request.sources.count)
            var combinedOutputs: [URL] = []
            for (index, source) in request.sources.enumerated() {
                try Task.checkCancellation()
                let singleRequest = ConversionRequest(
                    source: source,
                    format: request.format,
                    tool: request.tool,
                    options: request.options
                )
                let indexDouble = Double(index)
                let itemOutputs = try await runEngine(for: singleRequest, in: directory) { itemProgress in
                    progress((indexDouble + itemProgress) / total)
                }
                combinedOutputs.append(contentsOf: itemResultsSanitized(itemOutputs))
            }
            guard !combinedOutputs.isEmpty else {
                throw ConversionError.failed("No output was created. Try another format.")
            }
            progress(1)
            return combinedOutputs
        }

        let results = try await runEngine(for: request, in: directory, progress: progress)
        try Task.checkCancellation()
        guard !results.isEmpty, results.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw ConversionError.failed("No output was created. Try another format.")
        }
        progress(1)
        return results
    }

    private func itemResultsSanitized(_ urls: [URL]) -> [URL] {
        urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func isSingleOutputMultiSource(_ request: ConversionRequest) -> Bool {
        if request.format.isArchive && request.format != .extract { return true }
        if request.tool == .mergePDF { return true }
        if request.format == .pdf && request.sources.allSatisfy({ FileCategory.detect($0) == .pdf }) { return true }
        if request.format == .pdf && request.sources.allSatisfy({ FileCategory.detect($0) == .image }) { return true }
        return false
    }

    private func runEngine(
        for request: ConversionRequest,
        in directory: URL,
        progress: @escaping ConversionProgress
    ) async throws -> [URL] {
        let engine: any ConversionEngine
        if request.format.isArchive {
            engine = ArchiveConverter()
        } else if request.tool == .mergePDF || request.tool == .splitPDF || request.tool == .compressPDF || request.tool == .editPDFPages
                    || request.format == .pdf || FileCategory.detect(request.source) == .pdf {
            engine = PDFConverter()
        } else if request.tool == .trimAudio || request.format.isAudio {
            engine = AudioConverter()
        } else if request.tool == .compressVideo || FileCategory.detect(request.source) == .video {
            engine = VideoConverter()
        } else if FileCategory.detect(request.source) == .image {
            engine = ImageConverter()
        } else {
            throw ConversionError.unsupported("This conversion is not available for \(request.source.lastPathComponent).")
        }
        return try await engine.convert(request, in: directory, progress: progress)
    }
}

public enum FileUtilities {
    public static func outputURL(for source: URL, format: OutputFormat, in directory: URL, suffix: String? = nil) -> URL {
        let base = source.deletingPathExtension().lastPathComponent
        let name = suffix.map { "\(base)-\($0)" } ?? base
        return uniqueURL(in: directory, name: name + "." + format.fileExtension)
    }

    public static func uniqueURL(in directory: URL, name: String) -> URL {
        let cleanName = URL(fileURLWithPath: name).lastPathComponent
        let proposed = directory.appendingPathComponent(cleanName)
        guard FileManager.default.fileExists(atPath: proposed.path) else { return proposed }
        let ext = proposed.pathExtension
        let stem = proposed.deletingPathExtension().lastPathComponent
        var count = 2
        while true {
            let next = directory.appendingPathComponent("\(stem) \(count)" + (ext.isEmpty ? "" : ".\(ext)"))
            if !FileManager.default.fileExists(atPath: next.path) { return next }
            count += 1
        }
    }

    @discardableResult
    public static func saveCopy(of source: URL, to directory: URL) throws -> URL {
        let manager = FileManager.default
        let staging = directory.appendingPathComponent(".honeycrisp-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: source, to: staging)
        while true {
            let destination = uniqueURL(in: directory, name: source.lastPathComponent)
            do {
                // Publish only a complete copy; moveItem refuses to overwrite.
                try manager.moveItem(at: staging, to: destination)
                return destination
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
    }

    public static func parsePages(_ text: String, pageCount: Int) throws -> [Int] {
        guard pageCount > 0 else { throw ConversionError.invalidInput("This PDF has no pages.") }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Array(0..<pageCount) }
        var pages: [Int] = []
        for token in text.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = token.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let first = Int(parts[0].trimmingCharacters(in: .whitespaces)) else {
                throw ConversionError.invalidInput("Enter pages like 1, 3–5 (using a hyphen for ranges).")
            }
            let last: Int
            if parts.count == 2 {
                guard let number = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { throw ConversionError.invalidInput("Check the page range.") }
                last = number
            } else { last = first }
            guard first >= 1, last >= first, last <= pageCount else {
                throw ConversionError.invalidInput("Page numbers must be between 1 and \(pageCount).")
            }
            for page in first...last where !pages.contains(page - 1) { pages.append(page - 1) }
        }
        return pages
    }
}
