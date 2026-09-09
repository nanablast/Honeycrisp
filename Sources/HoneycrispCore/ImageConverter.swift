import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AppKit

public struct ImageConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        var image = try await Self.loadImage(request.source)
        try Task.checkCancellation()
        progress(0.2)
        if let crop = request.options.crop {
            guard crop.isValid else { throw ConversionError.invalidInput("The crop must stay inside the image.") }
            let rect = CGRect(x: crop.x * Double(image.width), y: crop.y * Double(image.height), width: crop.width * Double(image.width), height: crop.height * Double(image.height)).integral
            guard let cropped = image.cropping(to: rect) else { throw ConversionError.failed("The crop is too small. Increase its size.") }
            image = cropped
        }
        if request.options.width != nil || request.options.height != nil {
            let width = request.options.width ?? Int(Double(request.options.height!) * Double(image.width) / Double(image.height))
            let height = request.options.height ?? Int(Double(width) * Double(image.height) / Double(image.width))
            image = try Self.resize(image, width: width, height: height)
        }
        try Task.checkCancellation()
        progress(0.55)
        let suffix: String?
        switch request.tool {
        case .compressImage: suffix = "compressed"
        case .resizeImage: suffix = "resized"
        case .cropImage: suffix = "cropped"
        default: suffix = nil
        }
        let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory, suffix: suffix)
        try Self.write(image, to: output, format: request.format, quality: request.options.quality)
        progress(1)
        return [output]
    }

    public static func loadImage(_ url: URL) async throws -> CGImage {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 4096
            let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 4096
            guard width > 0, height > 0, Int64(width) * Int64(height) <= 160_000_000 else {
                throw ConversionError.invalidInput("This image is too large to process safely. Use an image under 160 megapixels.")
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) { return image }
        }
        if url.pathExtension.lowercased() == "svg" {
            return try await loadVector(url)
        }
        throw ConversionError.invalidInput("macOS could not read \(url.lastPathComponent). Check that it is a valid image.")
    }

    @MainActor private static func loadVector(_ url: URL) throws -> CGImage {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
            throw ConversionError.unsupported("macOS could not rasterize this SVG. Try exporting a simpler SVG or PNG from its editor.")
        }
        guard image.size.width * image.size.height <= 160_000_000 else { throw ConversionError.invalidInput("This SVG is too large to rasterize.") }
        let width = max(1, Int(ceil(image.size.width))), height = max(1, Int(ceil(image.size.height)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ConversionError.failed("Could not allocate the SVG image.")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let result = context.makeImage() else {
            throw ConversionError.failed("This SVG did not produce an image.")
        }
        return result
    }

    public static func resize(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard width > 0, height > 0, width <= 32768, height <= 32768, Int64(width) * Int64(height) <= 160_000_000 else {
            throw ConversionError.invalidInput("Choose positive dimensions below 32,768 pixels and 160 megapixels.")
        }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ConversionError.failed("There is not enough memory to resize this image.")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { throw ConversionError.failed("Could not resize this image.") }
        return output
    }

    public static func write(_ image: CGImage, to url: URL, format: OutputFormat, quality: Double = 0.85, dpi: Double? = nil) throws {
        guard let identifier = format.imageType,
              let destination = CGImageDestinationCreateWithURL(url as CFURL, identifier, 1, nil) else {
            throw ConversionError.unsupported("macOS does not have a \(format.label) encoder.")
        }
        let finalImage: CGImage
        if format == .jpg {
            guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw ConversionError.failed("Could not prepare the JPEG image.")
            }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let flattened = context.makeImage() else { throw ConversionError.failed("Could not prepare the JPEG image.") }
            finalImage = flattened
        } else { finalImage = image }
        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: max(0.05, min(1, quality)),
            kCGImagePropertyOrientation: 1
        ]
        if let dpi { properties[kCGImagePropertyDPIWidth] = dpi; properties[kCGImagePropertyDPIHeight] = dpi }
        CGImageDestinationAddImage(destination, finalImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ConversionError.failed("The \(format.label) encoder could not finish. Try PNG or JPEG.")
        }
    }
}
