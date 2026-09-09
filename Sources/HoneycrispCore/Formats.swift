import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum FileCategory: String, Sendable, CaseIterable {
    case image, video, audio, pdf, text, archive, folder, other

    public static func detect(_ url: URL) -> FileCategory {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return .folder }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "webp", "heic", "heif", "tiff", "tif", "svg", "gif", "bmp", "avif": return .image
        case "mp4", "mov", "m4v": return .video
        case "m4a", "wav", "flac", "caf", "aif", "aiff", "mp3": return .audio
        case "pdf": return .pdf
        case "txt", "md", "csv", "log": return .text
        case "zip", "tar", "gz", "gzip", "tgz": return .archive
        default: return .other
        }
    }

    public var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .pdf: "doc.richtext"
        case .text: "doc.text"
        case .archive: "archivebox"
        case .folder: "folder"
        case .other: "doc"
        }
    }
}

public enum OutputFormat: String, CaseIterable, Codable, Sendable, Identifiable {
    case png, jpg, heic, tiff, webp, gif, mp4, mov, m4a, wav, flac, caf, pdf, txt, zip, tar, gzip, extract
    public var id: String { rawValue }
    public var label: String { self == .extract ? "Extract" : (self == .gzip ? "GZIP" : rawValue.uppercased()) }
    public var fileExtension: String { self == .gzip ? "gz" : rawValue }
    public var imageType: CFString? {
        switch self {
        case .png: UTType.png.identifier as CFString
        case .jpg: UTType.jpeg.identifier as CFString
        case .heic: UTType.heic.identifier as CFString
        case .tiff: UTType.tiff.identifier as CFString
        case .gif: UTType.gif.identifier as CFString
        case .webp: UTType.webP.identifier as CFString
        default: nil
        }
    }
    public var isImage: Bool { imageType != nil }
    public var isAudio: Bool { [.m4a, .wav, .flac, .caf].contains(self) }
    public var isArchive: Bool { [.zip, .tar, .gzip, .extract].contains(self) }

    public static func matching(_ url: URL) -> OutputFormat? {
        let ext = url.pathExtension.lowercased()
        if ext == "jpeg" { return .jpg }
        if ext == "tif" { return .tiff }
        if ext == "heif" { return .heic }
        if ["gz", "tgz"].contains(ext) { return .gzip }
        return OutputFormat(rawValue: ext)
    }
}

public enum FileTool: String, Sendable, CaseIterable, Identifiable {
    case compressImage, resizeImage, cropImage, trimVideo, cropVideo, mergePDF, splitPDF
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .compressImage: "Compress"
        case .resizeImage: "Resize"
        case .cropImage, .cropVideo: "Crop"
        case .trimVideo: "Trim"
        case .mergePDF: "Merge"
        case .splitPDF: "Split"
        }
    }
    public var title: String {
        switch self {
        case .compressImage: "Compress Image"
        case .resizeImage: "Resize Image"
        case .cropImage: "Crop Image"
        case .trimVideo: "Trim Video"
        case .cropVideo: "Crop Video"
        case .mergePDF: "Merge PDFs"
        case .splitPDF: "Split PDF"
        }
    }
    public var symbol: String {
        switch self {
        case .compressImage: "arrow.down.right.and.arrow.up.left"
        case .resizeImage: "arrow.up.left.and.arrow.down.right"
        case .cropImage, .cropVideo: "crop"
        case .trimVideo: "scissors"
        case .mergePDF: "doc.on.doc"
        case .splitPDF: "rectangle.split.2x1"
        }
    }
}

public struct ConversionRecipe: Identifiable, Sendable, Equatable {
    public let format: OutputFormat
    public var id: String { format.rawValue }
    public var label: String { format.label }
    public init(format: OutputFormat) { self.format = format }
}

public struct FormatRegistry: Sendable {
    public let writableImages: Set<OutputFormat>

    public init() {
        let types = CGImageDestinationCopyTypeIdentifiers() as! [String]
        writableImages = Set(OutputFormat.allCases.filter { format in
            guard let identifier = format.imageType else { return false }
            return types.contains(identifier as String)
        })
    }

    public func recipes(for url: URL) -> [ConversionRecipe] {
        let formats: [OutputFormat]
        switch FileCategory.detect(url) {
        case .image: formats = [.png, .jpg, .heic, .tiff, .webp, .gif, .pdf].filter { !$0.isImage || writableImages.contains($0) }
        case .video: formats = [.mp4, .mov, .gif, .m4a, .wav, .flac, .caf]
        case .audio: formats = [.m4a, .wav, .flac, .caf]
        case .pdf: formats = [.png, .jpg, .txt]
        case .text: formats = [.pdf, .zip, .gzip]
        case .archive: formats = [.extract, .zip, .tar, .gzip]
        case .folder, .other: formats = [.zip, .tar, .gzip]
        }
        let current = OutputFormat.matching(url)
        return formats.filter { $0 != current }.map { ConversionRecipe(format: $0) }
    }

    public func tools(for url: URL) -> [FileTool] {
        switch FileCategory.detect(url) {
        case .image: [.compressImage, .resizeImage, .cropImage]
        case .video: [.trimVideo, .cropVideo]
        case .pdf: [.mergePDF, .splitPDF]
        default: []
        }
    }
}

/// Ring coordinates use the same top-left origin as the menu view.
public struct RingGeometry: Sendable {
    public var center: CGPoint
    public var count: Int
    public var outerRadius: Double = 140
    public var innerRadius: Double = 54
    public init(center: CGPoint, count: Int) { self.center = center; self.count = count }

    public func index(at point: CGPoint) -> Int? {
        guard count > 0 else { return nil }
        let dx = point.x - center.x, dy = point.y - center.y
        let distance = hypot(dx, dy)
        guard distance >= innerRadius, distance <= outerRadius + 14 else { return nil }
        let step = 2 * Double.pi / Double(count)
        let angle = (atan2(dy, dx) + .pi / 2 + step / 2 + 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi)
        return min(count - 1, Int(angle / step))
    }

    public func labelPoint(at index: Int) -> CGPoint {
        let angle = -.pi / 2 + Double(index) * 2 * .pi / Double(max(1, count))
        let radius = (innerRadius + outerRadius) / 2 + 2
        return CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
    }
}
