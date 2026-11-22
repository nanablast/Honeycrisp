import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AppKit

public struct ImageConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let suffix: String?
        switch request.tool {
        case .compressImage: suffix = "compressed"
        case .resizeImage: suffix = "resized"
        case .cropImage: suffix = "cropped"
        case .transformImage:
            let hasGeometryTransform = ((request.options.rotationDegrees % 360) != 0)
                || request.options.flipHorizontal
                || request.options.flipVertical
            suffix = hasGeometryTransform ? "transformed" : "clean"
        default: suffix = nil
        }
        let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory, suffix: suffix)

        if request.format == .txt {
            let image = try await Self.loadImage(request.source)
            try Task.checkCancellation()
            progress(0.4)
            let recognized = try OCRService.recognizeText(in: image)
            guard !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ConversionError.failed("No readable text was found in this image.")
            }
            try recognized.write(to: output, atomically: true, encoding: .utf8)
            progress(1)
            return [output]
        }

        if request.format == .gif,
           let source = CGImageSourceCreateWithURL(request.source as CFURL, nil),
           CGImageSourceGetType(source) as String? == UTType.gif.identifier,
           CGImageSourceGetCount(source) > 1 {
            try Self.convertAnimatedGIF(source: source, request: request, to: output, progress: progress)
            return [output]
        }

        var image = try await Self.loadImage(request.source)
        try Task.checkCancellation()
        progress(0.2)
        if let crop = request.options.crop {
            guard crop.isValid else { throw ConversionError.invalidInput("The crop must stay inside the image.") }
            let rect = CGRect(x: crop.x * Double(image.width), y: crop.y * Double(image.height), width: crop.width * Double(image.width), height: crop.height * Double(image.height)).integral
            guard let cropped = image.cropping(to: rect) else { throw ConversionError.failed("The crop is too small. Increase its size.") }
            image = cropped
        }
        image = try Self.transform(
            image,
            rotationDegrees: request.options.rotationDegrees,
            flipHorizontal: request.options.flipHorizontal,
            flipVertical: request.options.flipVertical
        )
        if request.options.width != nil || request.options.height != nil {
            let width = request.options.width ?? max(1, Int((Double(request.options.height!) * Double(image.width) / Double(image.height)).rounded()))
            let height = request.options.height ?? max(1, Int((Double(width) * Double(image.height) / Double(image.width)).rounded()))
            image = try Self.resize(image, width: width, height: height)
        }
        try Task.checkCancellation()
        progress(0.55)
        try Self.write(image, to: output, format: request.format, quality: request.options.quality)
        progress(1)
        return [output]
    }

    private static func convertAnimatedGIF(
        source: CGImageSource,
        request: ConversionRequest,
        to output: URL,
        progress: @escaping ConversionProgress
    ) throws {
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 1 else {
            throw ConversionError.invalidInput("This GIF has no animation frames.")
        }
        if let crop = request.options.crop {
            guard crop.isValid else { throw ConversionError.invalidInput("The crop must stay inside the image.") }
        }
        let containerProps = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let containerGIF = containerProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let loopCount = (containerGIF?[kCGImagePropertyGIFLoopCount] as? NSNumber)?.intValue ?? 0

        guard let destination = CGImageDestinationCreateWithURL(
            output as CFURL, UTType.gif.identifier as CFString, frameCount, nil
        ) else {
            throw ConversionError.failed("Could not create the animated GIF file.")
        }
        CGImageDestinationSetProperties(
            destination,
            [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loopCount]] as CFDictionary
        )

        progress(0.1)
        for index in 0..<frameCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                    throw ConversionError.invalidInput("macOS could not decode frame \(index + 1) of \(request.source.lastPathComponent).")
                }
                guard Int64(frame.width) * Int64(frame.height) <= 160_000_000 else {
                    throw ConversionError.invalidInput("This image is too large to process safely. Use an image under 160 megapixels.")
                }

                var processed = frame
                if let crop = request.options.crop {
                    let rect = CGRect(
                        x: crop.x * Double(processed.width),
                        y: crop.y * Double(processed.height),
                        width: crop.width * Double(processed.width),
                        height: crop.height * Double(processed.height)
                    ).integral
                    guard let cropped = processed.cropping(to: rect) else {
                        throw ConversionError.failed("The crop is too small. Increase its size.")
                    }
                    processed = cropped
                }

                processed = try Self.transform(
                    processed,
                    rotationDegrees: request.options.rotationDegrees,
                    flipHorizontal: request.options.flipHorizontal,
                    flipVertical: request.options.flipVertical
                )

                if request.options.width != nil || request.options.height != nil {
                    let targetWidth = request.options.width
                        ?? max(1, Int((Double(request.options.height!) * Double(processed.width) / Double(processed.height)).rounded()))
                    let targetHeight = request.options.height
                        ?? max(1, Int((Double(targetWidth) * Double(processed.height) / Double(processed.width)).rounded()))
                    processed = try Self.resize(processed, width: targetWidth, height: targetHeight)
                }

                let frameProps = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let frameGIF = frameProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                var gifDict: [CFString: Any] = [:]
                if let delay = frameGIF?[kCGImagePropertyGIFDelayTime] as? Double {
                    gifDict[kCGImagePropertyGIFDelayTime] = delay
                }
                if let unclamped = frameGIF?[kCGImagePropertyGIFUnclampedDelayTime] as? Double {
                    gifDict[kCGImagePropertyGIFUnclampedDelayTime] = unclamped
                }
                if gifDict.isEmpty {
                    gifDict[kCGImagePropertyGIFDelayTime] = 0.1
                }
                CGImageDestinationAddImage(destination, processed, [kCGImagePropertyGIFDictionary: gifDict] as CFDictionary)
            }
            progress(0.1 + 0.85 * Double(index + 1) / Double(frameCount))
        }

        guard CGImageDestinationFinalize(destination) else {
            throw ConversionError.failed("The GIF encoder could not finish. Try a smaller image or PNG.")
        }
        progress(1)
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

    public static func transform(
        _ image: CGImage,
        rotationDegrees: Int,
        flipHorizontal: Bool,
        flipVertical: Bool
    ) throws -> CGImage {
        let normalized = ((rotationDegrees % 360) + 360) % 360
        if normalized == 0 && !flipHorizontal && !flipVertical {
            return image
        }
        let swapSides = normalized == 90 || normalized == 270
        let outWidth = swapSides ? image.height : image.width
        let outHeight = swapSides ? image.width : image.height
        guard let context = CGContext(
            data: nil,
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ConversionError.failed("There is not enough memory to transform this image.")
        }
        context.interpolationQuality = .high
        context.translateBy(x: CGFloat(outWidth) / 2, y: CGFloat(outHeight) / 2)
        context.scaleBy(x: flipHorizontal ? -1 : 1, y: flipVertical ? -1 : 1)
        if normalized != 0 {
            context.rotate(by: -CGFloat(normalized) * .pi / 180)
        }
        context.draw(
            image,
            in: CGRect(
                x: -CGFloat(image.width) / 2,
                y: -CGFloat(image.height) / 2,
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            )
        )
        guard let result = context.makeImage() else {
            throw ConversionError.failed("Could not transform this image.")
        }
        return result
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
