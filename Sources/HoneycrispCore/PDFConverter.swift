import Foundation
@preconcurrency import PDFKit
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

public struct PDFConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let isImplicitMerge = request.sources.count > 1
            && request.format == .pdf
            && request.sources.allSatisfy { FileCategory.detect($0) == .pdf }
        if request.tool == .mergePDF || isImplicitMerge {
            return try merge(request, directory: directory, progress: progress)
        }
        if request.sources.allSatisfy({ FileCategory.detect($0) == .image }) {
            return try await imagesToPDF(request, directory: directory, progress: progress)
        }
        if FileCategory.detect(request.source) == .text {
            let ext = request.source.pathExtension.lowercased()
            if ["md", "markdown"].contains(ext) {
                return try MarkdownPDFRenderer.render(request, directory: directory, progress: progress)
            }
            if ["csv", "tsv"].contains(ext) {
                return try MarkdownPDFRenderer.renderCSV(request, directory: directory, progress: progress)
            }
            return try textToPDF(request, directory: directory, progress: progress)
        }
        let document = try open(request.source)
        let pages = request.options.pages ?? Array(0..<document.pageCount)
        guard !pages.isEmpty, pages.allSatisfy({ $0 >= 0 && $0 < document.pageCount }) else { throw ConversionError.invalidInput("Choose pages inside this PDF's page range.") }
        if request.tool == .splitPDF {
            return try pages.enumerated().map { index, pageNumber in
                try Task.checkCancellation()
                let split = PDFDocument()
                guard let page = document.page(at: pageNumber)?.copy() as? PDFPage else { throw ConversionError.failed("Could not read page \(pageNumber + 1).") }
                split.insert(page, at: 0)
                let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory, suffix: String(format: "page-%03d", pageNumber + 1))
                guard split.write(to: output) else { throw ConversionError.failed("Could not write page \(pageNumber + 1).") }
                progress(Double(index + 1) / Double(pages.count))
                return output
            }
        }
        if request.tool == .compressPDF {
            return try compressPDF(document: document, request: request, directory: directory, progress: progress)
        }
        if request.tool == .editPDFPages {
            return try editPages(document: document, pages: pages, request: request, directory: directory, progress: progress)
        }
        if request.format == .txt {
            let selectableText = pages.compactMap { document.page(at: $0)?.string }.joined(separator: "\n\n")
            let finalText: String
            if !selectableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalText = selectableText
            } else {
                var ocrPages: [String] = []
                for (index, pageNumber) in pages.enumerated() {
                    try Task.checkCancellation()
                    let recognized = try autoreleasepool { () -> String in
                        guard let page = document.page(at: pageNumber), let ref = page.pageRef else {
                            throw ConversionError.failed("Could not read page \(pageNumber + 1).")
                        }
                        let image = try Self.renderPage(ref, dpi: 200, pageNumber: pageNumber)
                        return try OCRService.recognizeText(in: image)
                    }
                    if !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ocrPages.append(recognized)
                    }
                    progress(Double(index + 1) / Double(pages.count))
                }
                finalText = ocrPages.joined(separator: "\n\n")
                guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ConversionError.unsupported("No readable text was found in this PDF.")
                }
            }
            let output = FileUtilities.outputURL(for: request.source, format: .txt, in: directory)
            try finalText.write(to: output, atomically: true, encoding: .utf8)
            progress(1)
            return [output]
        }
        guard [.png, .jpg].contains(request.format) else { throw ConversionError.unsupported("PDFs can be exported as PNG, JPG, or TXT.") }
        return try pages.enumerated().map { index, pageNumber in
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let page = document.page(at: pageNumber), let ref = page.pageRef else { throw ConversionError.failed("Could not read page \(pageNumber + 1).") }
                let image = try Self.renderPage(ref, dpi: 300, pageNumber: pageNumber)
                let suffix = document.pageCount > 1 ? String(format: "page-%03d", pageNumber + 1) : nil
                let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory, suffix: suffix)
                try ImageConverter.write(image, to: output, format: request.format, quality: request.options.quality, dpi: 300)
                progress(Double(index + 1) / Double(pages.count))
                return output
            }
        }
    }

    private func imagesToPDF(_ request: ConversionRequest, directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let suffix = request.sources.count > 1 ? "combined" : nil
        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory, suffix: suffix)
        var initialBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(output as CFURL, mediaBox: &initialBox, nil) else {
            throw ConversionError.failed("Could not create the PDF.")
        }
        for (index, sourceURL) in request.sources.enumerated() {
            try Task.checkCancellation()
            let image = try await ImageConverter.loadImage(sourceURL)
            var bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let boxData = withUnsafeBytes(of: &bounds) { Data($0) } as CFData
            context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
            context.draw(image, in: bounds)
            context.endPDFPage()
            progress(Double(index + 1) / Double(request.sources.count))
        }
        context.closePDF()
        progress(1)
        return [output]
    }

    private static func renderPage(_ ref: CGPDFPage, dpi: CGFloat, pageNumber: Int) throws -> CGImage {
        let box = ref.getBoxRect(.mediaBox)
        let rotated = abs(ref.rotationAngle % 180) == 90
        let width = Int(ceil((rotated ? box.height : box.width) * dpi / 72))
        let height = Int(ceil((rotated ? box.width : box.height) * dpi / 72))
        guard width > 0, height > 0, Int64(width) * Int64(height) <= 160_000_000 else {
            throw ConversionError.invalidInput("Page \(pageNumber + 1) is too large to render at \(Int(dpi)) DPI.")
        }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ConversionError.failed("Not enough memory to render page \(pageNumber + 1).")
        }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(target)
        context.concatenate(ref.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(ref)
        guard let image = context.makeImage() else {
            throw ConversionError.failed("Could not render page \(pageNumber + 1).")
        }
        return image
    }

    private func compressPDF(
        document: PDFDocument,
        request: ConversionRequest,
        directory: URL,
        progress: @escaping ConversionProgress
    ) throws -> [URL] {
        let dpi = CGFloat(max(72, min(300, request.options.pdfCompressionDPI)))
        let quality = max(0.15, min(0.95, request.options.quality))
        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory, suffix: "compressed")
        var initialBox = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        guard let context = CGContext(output as CFURL, mediaBox: &initialBox, nil) else {
            throw ConversionError.failed("Could not create the compressed PDF.")
        }
        for pageNumber in 0..<document.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = document.page(at: pageNumber), let ref = page.pageRef else {
                    throw ConversionError.failed("Could not read page \(pageNumber + 1).")
                }
                let rawBox = ref.getBoxRect(.mediaBox)
                let rotated = abs(ref.rotationAngle % 180) == 90
                var bounds = CGRect(
                    x: 0,
                    y: 0,
                    width: max(1, rotated ? rawBox.height : rawBox.width),
                    height: max(1, rotated ? rawBox.width : rawBox.height)
                )
                let rendered = try Self.renderPage(ref, dpi: dpi, pageNumber: pageNumber)
                let jpegBuffer = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(
                    jpegBuffer, UTType.jpeg.identifier as CFString, 1, nil
                ) else {
                    throw ConversionError.failed("Could not prepare compressed image for page \(pageNumber + 1).")
                }
                CGImageDestinationAddImage(destination, rendered, [
                    kCGImageDestinationLossyCompressionQuality: quality,
                    kCGImagePropertyOrientation: 1
                ] as CFDictionary)
                guard CGImageDestinationFinalize(destination),
                      let provider = CGDataProvider(data: jpegBuffer as CFData),
                      let compressedCGImage = CGImage(
                        jpegDataProviderSource: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                      ) else {
                    throw ConversionError.failed("Could not encode compressed page \(pageNumber + 1).")
                }
                let boxData = withUnsafeBytes(of: &bounds) { Data($0) } as CFData
                context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                context.draw(compressedCGImage, in: bounds)
                context.endPDFPage()
            }
            progress(Double(pageNumber + 1) / Double(document.pageCount))
        }
        context.closePDF()
        progress(1)
        return [output]
    }

    private func editPages(
        document: PDFDocument,
        pages: [Int],
        request: ConversionRequest,
        directory: URL,
        progress: @escaping ConversionProgress
    ) throws -> [URL] {
        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory, suffix: "edited")
        let edited = PDFDocument()
        let delta = ((request.options.pdfRotationDegrees % 360) + 360) % 360
        for (index, pageNumber) in pages.enumerated() {
            try Task.checkCancellation()
            guard let copy = document.page(at: pageNumber)?.copy() as? PDFPage else {
                throw ConversionError.failed("Could not read page \(pageNumber + 1).")
            }
            if delta != 0 {
                copy.rotation = (copy.rotation + delta) % 360
            }
            edited.insert(copy, at: edited.pageCount)
            progress(Double(index + 1) / Double(pages.count))
        }
        guard edited.write(to: output) else {
            throw ConversionError.failed("Could not save the edited PDF.")
        }
        progress(1)
        return [output]
    }

    private func open(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { throw ConversionError.invalidInput("This PDF could not be read or has no pages.") }
        guard !document.isLocked else { throw ConversionError.invalidInput("This PDF is password protected. Unlock a copy before converting it.") }
        return document
    }

    private func merge(_ request: ConversionRequest, directory: URL, progress: @escaping ConversionProgress) throws -> [URL] {
        guard request.sources.count >= 2 else { throw ConversionError.invalidInput("Add at least two PDFs to merge.") }
        let combined = PDFDocument()
        for (index, source) in request.sources.enumerated() {
            let document = try open(source)
            for number in 0..<document.pageCount {
                try Task.checkCancellation()
                guard let page = document.page(at: number)?.copy() as? PDFPage else { throw ConversionError.failed("Could not read a page in \(source.lastPathComponent).") }
                combined.insert(page, at: combined.pageCount)
            }
            progress(Double(index + 1) / Double(request.sources.count + 1))
        }
        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory, suffix: "merged")
        guard combined.write(to: output) else { throw ConversionError.failed("Could not save the merged PDF.") }
        progress(1)
        return [output]
    }

    public static func decodeText(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        if data.starts(with: [0xFE, 0xFF]), let decoded = String(data: data.dropFirst(2), encoding: .utf16BigEndian) {
            return decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
        }
        if data.starts(with: [0xFF, 0xFE]), let decoded = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) {
            return decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
        }
        if data.contains(0) { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]), let decoded = String(data: data.dropFirst(3), encoding: .utf8) {
            return decoded
        }
        if let decoded = String(data: data, encoding: .utf8) {
            return decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
        }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let decoded = String(data: data, encoding: gb18030) {
            return decoded
        }
        var converted: NSString?
        var usedLossyConversion: ObjCBool = false
        let detected = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted, usedLossyConversion: &usedLossyConversion)
        if detected != 0, !usedLossyConversion.boolValue, let text = converted as String? {
            return text
        }
        return nil
    }

    private func textToPDF(_ request: ConversionRequest, directory: URL, progress: @escaping ConversionProgress) throws -> [URL] {
        let bytes = try Data(contentsOf: request.source)
        guard bytes.count <= 20_000_000 else { throw ConversionError.invalidInput("Text-to-PDF supports text files up to 20 MB.") }
        guard let text = Self.decodeText(bytes) else { throw ConversionError.invalidInput("Could not decode this text file. Save it as UTF-8 before making a PDF.") }
        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory)
        var bounds = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        guard let context = CGContext(output as CFURL, mediaBox: &bounds, nil) else { throw ConversionError.failed("Could not create the PDF.") }
        let fallbackFont = CTFontCreateWithName("PingFangSC-Regular" as CFString, 12, nil)
        let baseDescriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontNameAttribute: "HelveticaNeue",
            kCTFontCascadeListAttribute: [CTFontCopyFontDescriptor(fallbackFont)]
        ] as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(baseDescriptor, 12, nil)
        let lineSpacing: CGFloat = 4
        let paragraphStyle = withUnsafeBytes(of: lineSpacing) { buffer in
            var setting = CTParagraphStyleSetting(
                spec: .lineSpacingAdjustment,
                valueSize: MemoryLayout<CGFloat>.size,
                value: buffer.baseAddress!
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        let string = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.1, alpha: 1)
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        let path = CGPath(rect: bounds.insetBy(dx: 44, dy: 48), transform: nil)
        var position = 0
        repeat {
            try Task.checkCancellation()
            context.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: position, length: 0), path, nil)
            CTFrameDraw(frame, context)
            let range = CTFrameGetVisibleStringRange(frame)
            guard range.length > 0 else { context.endPDFPage(); context.closePDF(); throw ConversionError.failed("Text layout could not advance to the next page.") }
            position += range.length
            context.endPDFPage()
            progress(Double(position) / Double(string.length))
        } while position < string.length
        context.closePDF()
        return [output]
    }
}
