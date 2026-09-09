import Foundation
@preconcurrency import PDFKit
import CoreGraphics
import CoreText

public struct PDFConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        if request.tool == .mergePDF { return try merge(request, directory: directory, progress: progress) }
        if FileCategory.detect(request.source) == .image {
            let image = try await ImageConverter.loadImage(request.source)
            let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory)
            var bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            guard let context = CGContext(output as CFURL, mediaBox: &bounds, nil) else { throw ConversionError.failed("Could not create the PDF.") }
            context.beginPDFPage(nil)
            context.draw(image, in: bounds)
            context.endPDFPage()
            context.closePDF()
            progress(1)
            return [output]
        }
        if FileCategory.detect(request.source) == .text { return try textToPDF(request, directory: directory, progress: progress) }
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
        if request.format == .txt {
            let text = pages.compactMap { document.page(at: $0)?.string }.joined(separator: "\n\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ConversionError.unsupported("This PDF has no selectable text. Scanned pages need OCR, which is not included yet.")
            }
            let output = FileUtilities.outputURL(for: request.source, format: .txt, in: directory)
            try text.write(to: output, atomically: true, encoding: .utf8)
            progress(1)
            return [output]
        }
        guard [.png, .jpg].contains(request.format) else { throw ConversionError.unsupported("PDFs can be exported as PNG, JPG, or TXT.") }
        return try pages.enumerated().map { index, pageNumber in
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let page = document.page(at: pageNumber), let ref = page.pageRef else { throw ConversionError.failed("Could not read page \(pageNumber + 1).") }
                let box = ref.getBoxRect(.mediaBox)
                let rotated = abs(ref.rotationAngle % 180) == 90
                let width = Int(ceil((rotated ? box.height : box.width) * 300 / 72))
                let height = Int(ceil((rotated ? box.width : box.height) * 300 / 72))
                guard width > 0, height > 0, Int64(width) * Int64(height) <= 160_000_000 else {
                    throw ConversionError.invalidInput("Page \(pageNumber + 1) is too large to render at 300 DPI.")
                }
                guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ConversionError.failed("Not enough memory to render page \(pageNumber + 1).") }
                let target = CGRect(x: 0, y: 0, width: width, height: height)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(target)
                context.concatenate(ref.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
                context.drawPDFPage(ref)
                guard let image = context.makeImage() else { throw ConversionError.failed("Could not render page \(pageNumber + 1).") }
                let suffix = document.pageCount > 1 ? String(format: "page-%03d", pageNumber + 1) : nil
                let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory, suffix: suffix)
                try ImageConverter.write(image, to: output, format: request.format, quality: request.options.quality, dpi: 300)
                progress(Double(index + 1) / Double(pages.count))
                return output
            }
        }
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

    private func textToPDF(_ request: ConversionRequest, directory: URL, progress: @escaping ConversionProgress) throws -> [URL] {
        let bytes = try Data(contentsOf: request.source)
        guard bytes.count <= 20_000_000 else { throw ConversionError.invalidInput("Text-to-PDF supports text files up to 20 MB.") }
        guard let text = String(data: bytes, encoding: .utf8) else { throw ConversionError.invalidInput("Save the text as UTF-8 before making a PDF.") }
        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory)
        var bounds = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        guard let context = CGContext(output as CFURL, mediaBox: &bounds, nil) else { throw ConversionError.failed("Could not create the PDF.") }
        let string = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 12, nil),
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
